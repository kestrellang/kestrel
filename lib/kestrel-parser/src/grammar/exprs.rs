//! Expressions.
//!
//! ```text
//! expr      = binary (('=' | op'=') expr)?            // ExprAssignment / ExprCompoundAssignment
//! binary    = operand (binop operand | 'is' 'not'? Ty | 'as?' Ty)*  // ExprBinary / ExprTypeTest / ExprCast
//! operand   = 'try' postfix                           // ExprTry
//!           | 'unsafe' (unop+ postfix | postfix)      // ExprUnsafe
//!           | 'consuming' postfix 'as?' Ty            // ExprCast (consuming downcast)
//!           | unop+ postfix                           // ExprUnary
//!           | postfix
//! postfix   = stmt_like tight*                        // if/while/loop/for/match/return/throw/unsafe {
//!           | primary tight* trailing* ('.' member tight*)*
//! tight     = '(' args ')'                            // no line break before `(`
//!           | '.' member                              // `.` touching the operand
//!           | '?' '.' member | '?' '.' '(' args ')'   // optional chain bind
//!           | '!' | '..'
//! trailing  = ('Identifier' ':')? closure             // same line as the call
//! ```
//!
//! Every expression node is wrapped as `Expression > ExprX`. Member access
//! extends a path: `a.b().c.d` is `ExprPath[Expression(ExprCall(…)) . c . d]`.
//!
//! **Condition mode** (if/while/for/match heads, match guards, `if let`
//! values) is the same grammar with a restriction: no trailing closures, no
//! assignment, no block-like primaries (`if`, closures, …), and a single
//! prefix operator. Parenthesised and bracketed sub-expressions lift the
//! restriction.

use kestrel_syntax_tree::SyntaxKind as K;

use super::blocks::{self, BlockFlavor};
use super::patterns::{at_param_pattern_start, param_pattern, pattern};
use super::types::{cast_target_ty, try_type_argument_list, ty};
use super::{delimited, is_label_keyword, matching_close};
use crate::core::{CompletedMarker, Marker, Parser};
use crate::syntax_error::{SyntaxError, codes};

/// A parsed expression: its `Expression` node and the kind inside it.
#[derive(Clone, Copy)]
pub(super) struct ExprInfo {
    pub cm: CompletedMarker,
    pub kind: K,
}

/// Tokens that can begin an expression.
pub(super) fn at_expr_start(p: &Parser<'_>) -> bool {
    p.at_any(&[
        K::Integer,
        K::Float,
        K::String,
        K::StringStart,
        K::RawString,
        K::Char,
        K::Boolean,
        K::Null,
        K::LBracket,
        K::LParen,
        K::LBrace,
        K::Dot,
        K::Identifier,
        K::Break,
        K::Continue,
        K::If,
        K::While,
        K::Loop,
        K::For,
        K::Match,
        K::Return,
        K::Throw,
        K::Try,
        K::Unsafe,
        K::Consuming,
        K::Minus,
        K::Plus,
        K::Bang,
        K::Not,
        K::DotDotLess,
        K::DotDotEquals,
        K::Ampersand,
        // A placeholder inside arguments; elsewhere `primary` reports E811.
        K::Underscore,
    ])
}

/// A full expression. Reports "expected expression" when none starts here.
pub(super) fn expr(p: &mut Parser<'_>) -> Option<ExprInfo> {
    let lhs = binary(p, false)?;
    let compound = is_compound_assign(p.current());
    if !(p.at(K::Equals) || compound) {
        return Some(lhs);
    }
    let kind = if compound {
        K::ExprCompoundAssignment
    } else {
        K::ExprAssignment
    };
    Some(wrap(p, lhs.cm, kind, |p| {
        p.bump_any();
        expr(p);
    }))
}

/// A condition expression (no assignment, no trailing closures).
pub(super) fn cond_expr(p: &mut Parser<'_>) -> Option<ExprInfo> {
    binary(p, true)
}

fn is_compound_assign(kind: Option<K>) -> bool {
    matches!(
        kind,
        Some(
            K::PlusEquals
                | K::MinusEquals
                | K::StarEquals
                | K::SlashEquals
                | K::PercentEquals
                | K::AmpersandEquals
                | K::PipeEquals
                | K::CaretEquals
                | K::LessLessEquals
                | K::GreaterGreaterEquals
        )
    )
}

/// Binding power of a binary operator: `(left, right)`. Higher binds
/// tighter. Left-associative operators have `right = left + 1`; `??` is
/// right-associative (`right = left`). **This is the operator table** — the
/// AST and HIR take the tree it produces as is.
///
/// | power | operators |
/// |------:|-----------|
/// | 5 | `\|>` (pipe: the whole left side is piped) |
/// | 10 | `or` |
/// | 15 | `??` (right-assoc) |
/// | 20 | `and` |
/// | 30 | `==` `!=` `<` `>` `<=` `>=` `is` (left-assoc: `a < b < c` is `(a < b) < c`) |
/// | 40 | `..=` `..<`, and the one-sided `a..` `..<b` `..=b` ([`RANGE_BP`]) |
/// | 50 | `+` `-` `\|` `^` |
/// | 60 | `*` `/` `%` `&` |
/// | 70 | `<<` `>>` |
/// | 80 | `as?` (binds tighter than every binary operator) |
///
/// `is` and `as?` take a type, not an expression, on the right, so they
/// are folded by [`type_operator`] rather than listed here.
pub(crate) fn binary_binding_power(kind: K) -> Option<(u8, u8)> {
    let prec = match kind {
        K::PipeGreater => 5,
        K::Or => 10,
        K::QuestionQuestion => return Some((15, 15)),
        K::And => 20,
        K::EqualsEquals
        | K::BangEquals
        | K::Less
        | K::Greater
        | K::LessEquals
        | K::GreaterEquals => 30,
        K::DotDotEquals | K::DotDotLess => RANGE_BP,
        K::Plus | K::Minus | K::Pipe | K::Caret => 50,
        K::Star | K::Slash | K::Percent | K::Ampersand => 60,
        K::LessLess | K::GreaterGreater => 70,
        _ => return None,
    };
    Some((prec, prec + 1))
}

fn is_unary_op(kind: Option<K>) -> bool {
    matches!(
        kind,
        Some(
            K::Minus | K::Plus | K::Bang | K::Not | K::DotDotLess | K::DotDotEquals | K::Ampersand
        )
    )
}

/// Wrap a completed `Expression` as `Expression > kind > (Expression, …)`.
fn wrap(
    p: &mut Parser<'_>,
    inner: CompletedMarker,
    kind: K,
    rest: impl FnOnce(&mut Parser<'_>),
) -> ExprInfo {
    let m = inner.precede(p);
    rest(p);
    let c = m.complete(p, kind);
    ExprInfo {
        cm: c.precede(p).complete(p, K::Expression),
        kind,
    }
}

/// Start `Expression > kind`; returns both markers (outer first).
fn start2(p: &mut Parser<'_>) -> (Marker, Marker) {
    let e = p.start();
    let k = p.start();
    (e, k)
}

fn finish2(p: &mut Parser<'_>, (e, k): (Marker, Marker), kind: K) -> ExprInfo {
    k.complete(p, kind);
    ExprInfo {
        cm: e.complete(p, K::Expression),
        kind,
    }
}

/// Precedence climbing over [`binary_binding_power`]: operands bind to the
/// tightest operator, so the CST has the final shape.
fn binary(p: &mut Parser<'_>, cond: bool) -> Option<ExprInfo> {
    binary_bp(p, cond, 0)
}

/// Binding power of every range operator: binary `a..<b` / `a..=b`, and the
/// one-sided forms, which group like a binary range missing an end —
/// `x + 2..` is `(x + 2)..`, `..<n - 1` is `..<(n - 1)`, `-2..` is `(-2)..`.
const RANGE_BP: u8 = 40;

/// Binding power of `is` / `as?`, which take a type on the right.
const IS_BP: u8 = 30;
const AS_BP: u8 = 80;

/// Fold `lhs is [not] T` or `lhs as? T` if one is at the cursor and binds
/// at least as tightly as `min_bp`.
fn type_operator(p: &mut Parser<'_>, lhs: ExprInfo, min_bp: u8) -> Option<ExprInfo> {
    match p.current() {
        Some(K::AsQuestion) if AS_BP >= min_bp => Some(wrap(p, lhs.cm, K::ExprCast, |p| {
            p.bump(K::AsQuestion);
            cast_target_ty(p);
        })),
        Some(K::Is) if IS_BP >= min_bp => Some(wrap(p, lhs.cm, K::ExprTypeTest, |p| {
            p.bump(K::Is);
            p.eat(K::Not);
            cast_target_ty(p);
        })),
        _ => None,
    }
}

fn binary_bp(p: &mut Parser<'_>, cond: bool, min_bp: u8) -> Option<ExprInfo> {
    let mut lhs = operand(p, cond)?;
    loop {
        if let Some(folded) = type_operator(p, lhs, min_bp) {
            lhs = folded;
            continue;
        }
        // Postfix `start..` closes everything to its left at range level.
        if p.at(K::DotDot) && RANGE_BP >= min_bp {
            lhs = wrap(p, lhs.cm, K::ExprPostfix, |p| p.bump(K::DotDot));
            continue;
        }
        let Some((left, right)) = p.current().and_then(binary_binding_power) else {
            break;
        };
        if left < min_bp {
            break;
        }
        lhs = wrap(p, lhs.cm, K::ExprBinary, |p| {
            p.bump_any();
            // operand() reports a missing right-hand side.
            binary_bp(p, cond, right);
        });
    }
    Some(lhs)
}

fn operand(p: &mut Parser<'_>, cond: bool) -> Option<ExprInfo> {
    if p.at(K::Consuming) {
        // `consuming` is only an expression prefix directly before `as?`.
        let m = start2(p);
        p.bump(K::Consuming);
        postfix(p, cond);
        if p.eat(K::AsQuestion) {
            cast_target_ty(p);
        } else {
            p.error_expected_what("'as?' after 'consuming'");
        }
        return Some(finish2(p, m, K::ExprCast));
    }
    if p.at(K::Try) {
        let m = start2(p);
        p.bump(K::Try);
        postfix(p, cond);
        return Some(finish2(p, m, K::ExprTry));
    }
    // `unsafe {` is the block form (a stmt-like primary, see `postfix`);
    // anything else after `unsafe` is its operand.
    if p.at(K::Unsafe) && !p.nth_at(1, K::LBrace) {
        let m = start2(p);
        p.bump(K::Unsafe);
        // The operand may itself start with a prefix operator (`unsafe &x`).
        if is_unary_op(p.current()) {
            unary(p, cond);
        } else {
            postfix(p, cond);
        }
        return Some(finish2(p, m, K::ExprUnsafe));
    }
    if is_unary_op(p.current()) {
        return Some(unary(p, cond));
    }
    postfix(p, cond)
}

/// One prefix operator applied to its operand. Outside conditions operators
/// stack (`--x`); in a condition exactly one is allowed.
fn unary(p: &mut Parser<'_>, cond: bool) -> ExprInfo {
    let m = start2(p);
    let is_amp = p.at(K::Ampersand);
    let is_range = p.at_any(&[K::DotDotLess, K::DotDotEquals]);
    p.bump_any();
    if is_amp {
        p.eat(K::Mutating);
    }
    if is_range {
        // `..<end` takes its end like a binary range's right operand.
        binary_bp(p, cond, RANGE_BP + 1);
    } else if !cond && is_unary_op(p.current()) {
        unary(p, cond);
    } else {
        postfix(p, cond);
    }
    finish2(p, m, K::ExprUnary)
}

// ----- postfix chains ----------------------------------------------------------

/// The operand being extended by postfix operators.
enum Chain {
    /// A finished `Expression` whose inner node is `kind`.
    Done(CompletedMarker, K),
    /// An open `ExprPath` (path or member access); `outer` is the
    /// `Expression` started before it, if any.
    Path { path: Marker, outer: Option<Marker> },
    /// An open `ExprCall` whose `ArgumentList` is still open, so trailing
    /// closures can join it.
    Call { call: Marker, args: Marker },
}

fn close(p: &mut Parser<'_>, chain: Chain) -> ExprInfo {
    match chain {
        Chain::Done(cm, kind) => ExprInfo { cm, kind },
        Chain::Path { path, outer } => {
            let c = path.complete(p, K::ExprPath);
            let cm = match outer {
                Some(o) => o.complete(p, K::Expression),
                None => c.precede(p).complete(p, K::Expression),
            };
            ExprInfo {
                cm,
                kind: K::ExprPath,
            }
        },
        Chain::Call { call, args } => {
            args.complete(p, K::ArgumentList);
            let c = call.complete(p, K::ExprCall);
            ExprInfo {
                cm: c.precede(p).complete(p, K::Expression),
                kind: K::ExprCall,
            }
        },
    }
}

/// A postfix chain. When it holds a `?.` bind it is wrapped in
/// `ExprOptionalChain`, so the chain's extent — what `.None` skips — is
/// fixed here: everything up to the first binary operator, cast or closing
/// delimiter.
fn postfix(p: &mut Parser<'_>, cond: bool) -> Option<ExprInfo> {
    let mut binds = false;
    let info = if cond {
        let chain = cond_primary(p)?;
        let mut chain = tight_ops(p, chain, true, &mut binds);
        // A condition's `{` is normally its body; it is a trailing closure
        // only when the body brace still follows: `match xs.find { … } {`.
        while at_cond_trailing_closure(p) {
            let before = p.token_pos();
            chain = trailing_closures(p, chain, at_cond_trailing_closure);
            if p.token_pos() == before {
                break; // this operand takes no closure (`5 { … } {`)
            }
            chain = tight_ops(p, chain, true, &mut binds);
        }
        close(p, chain)
    } else if at_stmt_like(p) {
        let info = stmt_like(p);
        let chain = tight_ops(p, Chain::Done(info.cm, info.kind), false, &mut binds);
        close(p, chain)
    } else {
        let chain = primary(p)?;
        let mut chain = tight_ops(p, chain, false, &mut binds);
        // Each link of a `.member` chain, on this line or a later one, may
        // take trailing closures: `xs.filter { … }.map { … }`.
        loop {
            chain = trailing_closures(p, chain, at_trailing_closure);
            // A `.` on a later line never continues a bare `{ … }`: in a
            // match it starts the next arm's pattern (`=> { … }` then `.Nil =>`).
            if !p.at(K::Dot) || matches!(chain, Chain::Done(_, K::ExprClosure)) {
                break;
            }
            chain = member(p, chain, true);
            chain = tight_ops(p, chain, false, &mut binds);
        }
        close(p, chain)
    };
    if !binds {
        return Some(info);
    }
    Some(wrap(p, info.cm, K::ExprOptionalChain, |_| {}))
}

/// `?` joined to a following `.`: an optional-chain bind.
fn at_optional_bind(p: &Parser<'_>) -> bool {
    p.at(K::Question) && p.nth_at(1, K::Dot) && p.joined_at(p.token_pos() + 1)
}

/// Calls, adjacent member accesses, `?.` binds and `!`. In a
/// condition, `.` may also follow a line break and `init` is not a member
/// name. Sets `binds` when a `?.` is consumed.
fn tight_ops(p: &mut Parser<'_>, mut chain: Chain, cond: bool, binds: &mut bool) -> Chain {
    loop {
        match p.current() {
            Some(K::LParen) if !p.nl_before() => chain = call(p, chain),
            Some(K::Dot) if cond || p.joined_at(p.token_pos()) => {
                chain = member(p, chain, !cond);
            },
            Some(K::Question) if at_optional_bind(p) => {
                // `a?.b` keeps the `.` for the member access; `f?.(x)` has
                // no member, so the bind owns it and the call follows.
                let info = close(p, chain);
                let w = wrap(p, info.cm, K::ExprOptionalBind, |p| {
                    p.bump(K::Question);
                    if p.nth_at(1, K::LParen) {
                        p.bump(K::Dot);
                    }
                });
                *binds = true;
                // `?.b` / `?.0`: the joined-`.` arm takes the member next.
                chain = Chain::Done(w.cm, w.kind);
            },
            Some(K::Bang) => {
                let info = close(p, chain);
                let w = wrap(p, info.cm, K::ExprPostfix, |p| p.bump_any());
                chain = Chain::Done(w.cm, w.kind);
            },
            _ => return chain,
        }
    }
}

/// `.name[args]?` (extends a path), `.0` (tuple index), or a bare `.`.
fn member(p: &mut Parser<'_>, chain: Chain, allow_init: bool) -> Chain {
    if p.nth_at(1, K::Integer) {
        let info = close(p, chain);
        let w = wrap(p, info.cm, K::ExprTupleIndex, |p| {
            p.bump(K::Dot);
            p.bump(K::Integer);
        });
        return Chain::Done(w.cm, w.kind);
    }
    let chain = match chain {
        Chain::Path { .. } => chain,
        other => {
            let info = close(p, other);
            Chain::Path {
                path: info.cm.precede(p),
                outer: None,
            }
        },
    };
    p.bump(K::Dot);
    match p.current() {
        Some(K::Identifier) => p.bump(K::Identifier),
        Some(K::Init) if allow_init => p.bump_as(K::Identifier),
        _ => {
            let range = p.prev_range().unwrap_or_else(|| p.error_range());
            p.push_error(SyntaxError::new(
                codes::EXPECTED_MEMBER_NAME,
                "expected identifier after `.`",
                range,
            ));
            return chain;
        },
    }
    if p.at(K::LBracket) {
        try_type_argument_list(p);
    }
    chain
}

/// `(args)` applied to the chain.
fn call(p: &mut Parser<'_>, chain: Chain) -> Chain {
    let info = close(p, chain);
    let call = info.cm.precede(p);
    let args = p.start();
    argument_list_body(p);
    Chain::Call { call, args }
}

/// `( arg, label: arg, … )` — the caller has opened the `ArgumentList`.
/// Inside, `_` is a placeholder (see [`argument`] and [`primary`]).
fn argument_list_body(p: &mut Parser<'_>) {
    let outer = p.enter_arguments();
    delimited(p, K::LParen, K::RParen, true, |p| {
        if !at_expr_start(p) && !at_label(p) {
            p.error_expected_what("expression");
            return false;
        }
        argument(p);
        true
    });
    p.set_arg_depth(outer);
}

/// `label:` at the cursor (an identifier or keyword followed by `:`).
fn at_label(p: &Parser<'_>) -> bool {
    p.nth(0)
        .is_some_and(|k| k == K::Identifier || is_label_keyword(k))
        && p.nth_at(1, K::Colon)
}

fn argument(p: &mut Parser<'_>) {
    let m = p.start();
    if at_label(p) {
        p.bump_as(K::Identifier);
        p.bump(K::Colon);
    }
    if p.at(K::Underscore) && p.at_any_nth(1, &[K::Comma, K::RParen]) {
        // A hole: `_` is the whole argument (`f(_, 1)`, `f(x: _)`).
        let h = start2(p);
        p.bump(K::Underscore);
        finish2(p, h, K::ExprPlaceholder);
    } else {
        expr(p);
    }
    m.complete(p, K::Argument);
}

/// A trailing closure follows on the same line: `{ … }` or `label: { … }`.
fn at_trailing_closure(p: &Parser<'_>) -> bool {
    if p.at(K::LBrace) {
        return !p.nl_before() && !super::items::at_observer_block(p);
    }
    p.at(K::Identifier)
        && !p.nl_before()
        && p.nth_at(1, K::Colon)
        && !p.nth_nl_before(1)
        && p.nth_at(2, K::LBrace)
        && !p.nth_nl_before(2)
}

/// In a condition (`if`/`while`/`match`/`for` head), a same-line `{ … }` is
/// a trailing closure only if the head goes on, on that line, to another
/// `{` — the body. Anything that ends an expression first (`;`, `,`, `=`,
/// `=>`, `else`, a closer, a line break) means this `{` is the body.
fn at_cond_trailing_closure(p: &Parser<'_>) -> bool {
    if !p.at(K::LBrace) || p.nl_before() {
        return false;
    }
    let Some(close) = p.closer_of(p.token_pos()) else {
        return false;
    };
    let mut i = close + 1;
    while !p.nl_before_at(i) {
        match p.kind_at(i) {
            Some(K::LBrace) => return true,
            Some(K::LParen | K::LBracket) => match p.closer_of(i) {
                Some(c) => i = c + 1,
                None => return false,
            },
            Some(
                K::Semicolon
                | K::Comma
                | K::Equals
                | K::FatArrow
                | K::Else
                | K::RBrace
                | K::RParen
                | K::RBracket
                // A statement keyword can't continue the head, so the `{`
                // seen so far was the body: `match g(1) { … } if c { … }`.
                | K::If
                | K::While
                | K::For
                | K::Loop
                | K::Match
                | K::Let
                | K::Var
                | K::Guard
                | K::Return
                | K::Break
                | K::Continue
                | K::Throw
                | K::Deinit,
            )
            | None => return false,
            Some(_) => i += 1,
        }
    }
    false
}

/// Attach trailing closures. They join an open call's argument list (after
/// its `)`, in source order) or turn a path into a call; other operands take
/// none. `at` says whether the cursor starts one.
fn trailing_closures(p: &mut Parser<'_>, chain: Chain, at: fn(&Parser<'_>) -> bool) -> Chain {
    if !at(p) {
        return chain;
    }
    let (call, args) = match chain {
        Chain::Done(..) => return chain,
        Chain::Call { call, args } => (call, args),
        path @ Chain::Path { .. } => {
            let info = close(p, path);
            (info.cm.precede(p), p.start())
        },
    };
    while at(p) {
        let a = p.start();
        if p.at(K::Identifier) {
            p.bump(K::Identifier);
            p.bump(K::Colon);
        }
        closure(p);
        a.complete(p, K::Argument);
    }
    Chain::Call { call, args }
}

// ----- primaries -------------------------------------------------------------

/// `label: while|loop|for` or a block-like keyword at the cursor.
fn at_stmt_like(p: &Parser<'_>) -> bool {
    match p.current() {
        Some(K::If | K::While | K::Loop | K::For | K::Match | K::Return | K::Throw) => true,
        Some(K::Unsafe) => p.nth_at(1, K::LBrace),
        Some(K::Identifier) => {
            p.nth_at(1, K::Colon) && p.at_any_nth(2, &[K::While, K::Loop, K::For])
        },
        _ => false,
    }
}

fn stmt_like(p: &mut Parser<'_>) -> ExprInfo {
    match p.current() {
        Some(K::If) => if_expr(p),
        Some(K::Match) => match_expr(p),
        Some(K::Return | K::Throw) => return_or_throw(p),
        Some(K::Unsafe) => unsafe_block(p),
        _ => loop_expr(p),
    }
}

/// `unsafe { … }`: a block (not a closure) whose items are an unsafe context.
fn unsafe_block(p: &mut Parser<'_>) -> ExprInfo {
    let m = start2(p);
    p.bump(K::Unsafe);
    blocks::inline_block(p);
    finish2(p, m, K::ExprUnsafeBlock)
}

fn primary(p: &mut Parser<'_>) -> Option<Chain> {
    let info = match p.current() {
        Some(K::Integer | K::Float | K::String | K::RawString | K::Char | K::Boolean | K::Null) => {
            literal(p)
        },
        Some(K::StringStart) => interpolated_string(p),
        Some(K::LBracket) => array_or_dict(p),
        Some(K::LParen) => paren(p),
        Some(K::Break | K::Continue) => jump(p),
        Some(K::LBrace) => closure(p),
        Some(K::Dot) => implicit_member(p),
        Some(K::Identifier) => return Some(path(p)),
        Some(K::Underscore) => placeholder_use(p),
        _ => {
            p.error_expected_what("expression");
            return None;
        },
    };
    Some(Chain::Done(info.cm, info.kind))
}

/// `_` inside a larger argument (`_.name`, `_ * 2`): it starts a postfix
/// chain like any primary. Outside arguments it is E811; the node is still
/// built so recovery sees one operand.
fn placeholder_use(p: &mut Parser<'_>) -> ExprInfo {
    if !p.in_arguments() && !at_bare_tuple_element(p) {
        let range = p.range_of(p.token_pos());
        p.push_error(SyntaxError::new(
            codes::MISPLACED_PLACEHOLDER,
            "`_` here isn't a placeholder: `_` is a placeholder only inside a call's \
             arguments (`f(_, 1)`, `map(_.name)`, `map(_ * 2)`); use `{ it … }` otherwise",
            range,
        ));
    }
    let m = start2(p);
    p.bump(K::Underscore);
    finish2(p, m, K::ExprPlaceholderUse)
}

/// `_` alone as a tuple element: `(a, _) = pair()` discards that part. Only
/// an assignment target can say that, which lowering knows and the parser
/// doesn't, so lowering reports E811 for every other use.
fn at_bare_tuple_element(p: &Parser<'_>) -> bool {
    let pos = p.token_pos();
    let after = p.nth_at(1, K::Comma) || p.nth_at(1, K::RParen);
    let before = pos > 0 && matches!(p.kind_at(pos - 1), Some(K::LParen | K::Comma));
    after && before
}

fn cond_primary(p: &mut Parser<'_>) -> Option<Chain> {
    let info = match p.current() {
        Some(K::Integer | K::Float | K::String | K::RawString | K::Char | K::Boolean | K::Null) => {
            literal(p)
        },
        Some(K::StringStart) => interpolated_string(p),
        Some(K::LBracket) => array_or_dict(p),
        Some(K::LParen) => paren(p),
        Some(K::Dot) => implicit_member(p),
        Some(K::Identifier) => return Some(path(p)),
        Some(K::Underscore) => placeholder_use(p),
        _ => {
            p.error_expected_what("expression");
            return None;
        },
    };
    Some(Chain::Done(info.cm, info.kind))
}

fn literal(p: &mut Parser<'_>) -> ExprInfo {
    let kind = match p.current() {
        Some(K::Integer) => K::ExprInteger,
        Some(K::Float) => K::ExprFloat,
        Some(K::String) => K::ExprString,
        Some(K::RawString) => K::ExprRawString,
        Some(K::Char) => K::ExprChar,
        Some(K::Boolean) => K::ExprBool,
        _ => K::ExprNull,
    };
    let m = start2(p);
    p.bump_any();
    finish2(p, m, kind)
}

/// `"text \(expr) text \(expr:spec)"` — `ExprInterpolatedString` with
/// `StringFragment` tokens and one `StringInterpolation` node per hole.
fn interpolated_string(p: &mut Parser<'_>) -> ExprInfo {
    let m = start2(p);
    let start = p.token_pos();
    p.bump(K::StringStart);
    loop {
        match p.current() {
            Some(K::StringFragment) => p.bump(K::StringFragment),
            Some(K::InterpStart) => interpolation(p),
            Some(K::StringEnd) => {
                p.bump(K::StringEnd);
                break;
            },
            _ => {
                let range = p.range_of(start);
                p.push_error(SyntaxError::new(
                    codes::UNCLOSED_DELIMITER,
                    "unterminated string literal",
                    range,
                ));
                break;
            },
        }
    }
    finish2(p, m, K::ExprInterpolatedString)
}

/// `\( expr (: spec)? )`. A hole that does not parse cleanly keeps its
/// tokens in an `Error` node, so nothing downstream lowers half an
/// expression; its errors say they are in an interpolation.
fn interpolation(p: &mut Parser<'_>) {
    let m = p.start();
    p.bump(K::InterpStart);
    let cp = p.checkpoint();
    p.enter_hole();
    let body = p.start();
    if !p.at(K::InterpEnd) && !p.at(K::Colon) {
        expr(p);
    } else {
        p.error_expected_what("expression");
    }
    if !p.at_any(&[K::InterpEnd, K::Colon]) && !p.at_eof() {
        // One diagnostic per broken hole: leftover tokens after an error
        // in the expression are its cascade, not a second mistake.
        if !p.has_errors_since(&cp) {
            p.error_expected(&[K::InterpEnd]);
        }
        while !p.at_any(&[K::InterpEnd, K::Colon]) && !p.at_eof() {
            p.bump_balanced();
        }
    }
    p.exit_hole();
    if p.has_errors_since(&cp) {
        body.complete(p, K::Error);
    } else {
        body.abandon(p);
    }
    if p.at(K::Colon) {
        let f = p.start();
        p.bump(K::Colon);
        p.eat(K::FormatSpec);
        f.complete(p, K::FormatSpecifier);
    }
    p.expect(K::InterpEnd);
    m.complete(p, K::StringInterpolation);
}

/// `name[args]? (. name[args]?)*` — dots may follow line breaks.
fn path(p: &mut Parser<'_>) -> Chain {
    let outer = p.start();
    let path = p.start();
    p.bump(K::Identifier);
    if p.at(K::LBracket) {
        try_type_argument_list(p);
    }
    while p.at(K::Dot) && p.nth_at(1, K::Identifier) {
        p.bump(K::Dot);
        p.bump(K::Identifier);
        if p.at(K::LBracket) {
            try_type_argument_list(p);
        }
    }
    Chain::Path {
        path,
        outer: Some(outer),
    }
}

/// `[]`, `[:]`, `[a, b]`, `[k: v, …]`.
fn array_or_dict(p: &mut Parser<'_>) -> ExprInfo {
    let m = start2(p);
    p.bump(K::LBracket);
    if p.at(K::Colon) && p.nth_at(1, K::RBracket) {
        p.bump(K::Colon);
        p.bump(K::RBracket);
        return finish2(p, m, K::ExprDictionary);
    }
    if p.eat(K::RBracket) {
        return finish2(p, m, K::ExprArray);
    }
    let Some(first) = expr(p) else {
        p.err_recover_balanced(|p| p.at(K::RBracket));
        p.eat(K::RBracket);
        return finish2(p, m, K::ExprArray);
    };
    if p.at(K::Colon) {
        let entry = first.cm.precede(p);
        p.bump(K::Colon);
        expr(p);
        entry.complete(p, K::DictionaryEntry);
        while p.eat(K::Comma) {
            if p.at(K::RBracket) {
                break;
            }
            let entry = p.start();
            expr(p);
            p.expect(K::Colon);
            expr(p);
            entry.complete(p, K::DictionaryEntry);
        }
        p.expect(K::RBracket);
        return finish2(p, m, K::ExprDictionary);
    }
    while p.eat(K::Comma) {
        if p.at(K::RBracket) {
            break;
        }
        if expr(p).is_none() {
            break;
        }
    }
    p.expect(K::RBracket);
    finish2(p, m, K::ExprArray)
}

/// `()`, `(e)`, `(e,)`, `(e, f)`.
fn paren(p: &mut Parser<'_>) -> ExprInfo {
    let m = start2(p);
    p.bump(K::LParen);
    if p.eat(K::RParen) {
        return finish2(p, m, K::ExprUnit);
    }
    expr(p);
    if !p.at(K::Comma) {
        p.expect(K::RParen);
        return finish2(p, m, K::ExprGrouping);
    }
    while p.eat(K::Comma) {
        if p.at(K::RParen) {
            break;
        }
        if expr(p).is_none() {
            break;
        }
    }
    p.expect(K::RParen);
    finish2(p, m, K::ExprTuple)
}

/// `break label?` / `continue label?`.
fn jump(p: &mut Parser<'_>) -> ExprInfo {
    let kind = if p.at(K::Break) {
        K::ExprBreak
    } else {
        K::ExprContinue
    };
    let m = start2(p);
    p.bump_any();
    p.eat(K::Identifier);
    finish2(p, m, kind)
}

/// `return expr?` / `throw expr`.
fn return_or_throw(p: &mut Parser<'_>) -> ExprInfo {
    let is_throw = p.at(K::Throw);
    let m = start2(p);
    p.bump_any();
    if at_expr_start(p) {
        expr(p);
    } else if is_throw {
        let range = p.error_range();
        p.push_error(SyntaxError::new(
            codes::THROW_WITHOUT_VALUE,
            "expected expression after `throw`",
            range,
        ));
    }
    finish2(
        p,
        m,
        if is_throw {
            K::ExprThrow
        } else {
            K::ExprReturn
        },
    )
}

/// `.Case` or `.Case(args)`.
fn implicit_member(p: &mut Parser<'_>) -> ExprInfo {
    let m = start2(p);
    p.bump(K::Dot);
    if p.at(K::Identifier) {
        let n = p.start();
        p.bump(K::Identifier);
        n.complete(p, K::Name);
    } else {
        let range = p.prev_range().unwrap_or_else(|| p.error_range());
        p.push_error(SyntaxError::new(
            codes::EXPECTED_MEMBER_NAME,
            "expected identifier after `.`",
            range,
        ));
    }
    if p.at(K::LParen) && !p.nl_before() {
        let args = p.start();
        argument_list_body(p);
        args.complete(p, K::ArgumentList);
    }
    finish2(p, m, K::ExprImplicitMemberAccess)
}

/// `{ (params) in body }`, `{ a, b in body }` or `{ body }`.
/// A closure literal resets the argument depth: `_` in its body is not a
/// placeholder of an enclosing call (`f({ _.x })` is E811; use `it`).
pub(super) fn closure(p: &mut Parser<'_>) -> ExprInfo {
    let m = start2(p);
    let depth = p.set_arg_depth(0);
    p.bump(K::LBrace);
    if p.at(K::LParen) && at_closure_params(p) {
        closure_params(p);
        p.expect(K::In);
    } else if let Some(count) = bare_closure_param_count(p) {
        bare_closure_params(p, count);
        p.bump(K::In);
    }
    blocks::block_items(p, BlockFlavor::Closure);
    p.expect(K::RBrace);
    p.set_arg_depth(depth);
    finish2(p, m, K::ExprClosure)
}

/// Shorthand parameters without parentheses: `{ c in … }`, `{ a, b in … }`,
/// `{ _ in … }`. Names and `_` only (types need the parenthesized form).
/// Returns how many there are when the list ends in `in`.
fn bare_closure_param_count(p: &Parser<'_>) -> Option<usize> {
    let mut n = 0;
    loop {
        if !p.at_any_nth(2 * n, &[K::Identifier, K::Underscore]) {
            return None;
        }
        n += 1;
        match p.nth(2 * n - 1) {
            Some(K::In) => return Some(n),
            Some(K::Comma) => {},
            _ => return None,
        }
    }
}

/// `a, b` before `in`, as the same `ClosureParams` node the parenthesized
/// form builds.
fn bare_closure_params(p: &mut Parser<'_>, count: usize) {
    let m = p.start();
    for i in 0..count {
        if i > 0 {
            p.bump(K::Comma);
        }
        let param = p.start();
        param_pattern(p);
        param.complete(p, K::ClosureParam);
    }
    m.complete(p, K::ClosureParams);
}

/// The `(` at the cursor closes on a `)` that is followed by `in`.
fn at_closure_params(p: &Parser<'_>) -> bool {
    matching_close(p, p.token_pos()).is_some_and(|close| p.kind_at(close + 1) == Some(K::In))
}

fn closure_params(p: &mut Parser<'_>) {
    let m = p.start();
    delimited(p, K::LParen, K::RParen, true, |p| {
        let param = p.start();
        p.eat(K::Mutating);
        if !at_param_pattern_start(p) {
            p.error_expected_what("pattern");
            param.complete(p, K::ClosureParam);
            return false;
        }
        param_pattern(p);
        if p.eat(K::Colon) {
            ty(p);
        }
        param.complete(p, K::ClosureParam);
        true
    });
    m.complete(p, K::ClosureParams);
}

// ----- control flow ------------------------------------------------------------

/// `if cond, let p = v, … { } (else (if … | { }))?`
fn if_expr(p: &mut Parser<'_>) -> ExprInfo {
    let m = start2(p);
    p.bump(K::If);
    condition_list(p, K::IfLetCondition);
    blocks::inline_block(p);
    if p.at(K::Else) {
        let e = p.start();
        p.bump(K::Else);
        if p.at(K::If) {
            expr(p);
        } else {
            blocks::inline_block(p);
        }
        e.complete(p, K::ElseClause);
    }
    finish2(p, m, K::ExprIf)
}

/// Comma-separated conditions; `let` conditions get `let_kind` nodes.
pub(super) fn condition_list(p: &mut Parser<'_>, let_kind: K) {
    loop {
        if p.at(K::Let) {
            let_condition(p, let_kind, false);
        } else {
            cond_expr(p);
        }
        if !p.eat(K::Comma) {
            break;
        }
    }
}

/// `let pattern = value` as a `kind` node. The value is a condition
/// expression unless `full` (guard conditions take full expressions).
pub(super) fn let_condition(p: &mut Parser<'_>, kind: K, full: bool) {
    let m = p.start();
    p.bump(K::Let);
    pattern(p);
    p.expect(K::Equals);
    if full {
        expr(p);
    } else {
        cond_expr(p);
    }
    m.complete(p, kind);
}

/// `label:? while …`, `label:? loop …`, `label:? for …`.
fn loop_expr(p: &mut Parser<'_>) -> ExprInfo {
    let m = start2(p);
    if p.at(K::Identifier) {
        let l = p.start();
        p.bump(K::Identifier);
        p.bump(K::Colon);
        l.complete(p, K::LoopLabel);
    }
    let kind = match p.current() {
        Some(K::While) => {
            p.bump(K::While);
            if p.at(K::Let) {
                condition_list(p, K::WhileLetCondition);
            } else {
                cond_expr(p);
            }
            K::ExprWhile
        },
        Some(K::For) => {
            p.bump(K::For);
            let fp = p.start();
            pattern(p);
            fp.complete(p, K::ForPattern);
            p.expect(K::In);
            let it = p.start();
            cond_expr(p);
            it.complete(p, K::ForIterable);
            K::ExprFor
        },
        _ => {
            p.bump(K::Loop);
            K::ExprLoop
        },
    };
    blocks::inline_block(p);
    finish2(p, m, kind)
}

/// `match scrutinee { pattern (if guard)? => expr, … }`.
fn match_expr(p: &mut Parser<'_>) -> ExprInfo {
    let m = start2(p);
    p.bump(K::Match);
    cond_expr(p);
    if p.expect(K::LBrace) {
        while !p.at(K::RBrace) && !p.at_eof() {
            let block_body = match_arm(p);
            if p.eat(K::Comma) {
                continue;
            }
            // Like Rust, a `=> { … }` arm needs no comma before an arm on
            // the next line.
            if block_body && p.nl_before() && super::patterns::at_pattern_start(p) {
                continue;
            }
            if !p.at(K::RBrace) && !p.at_eof() {
                p.error_expected(&[K::Comma, K::RBrace]);
                p.err_recover_balanced(|p| p.at_any(&[K::Comma, K::RBrace]));
                p.eat(K::Comma);
            }
        }
        p.expect(K::RBrace);
    }
    finish2(p, m, K::ExprMatch)
}

/// Parse one arm; returns whether its body is a `{ … }` block.
fn match_arm(p: &mut Parser<'_>) -> bool {
    if !super::patterns::at_pattern_start(p) {
        p.error_expected_what("pattern");
        p.err_recover_balanced(|p| p.at_any(&[K::Comma, K::RBrace]));
        return false;
    }
    let m = p.start();
    pattern(p);
    if p.at(K::If) {
        let g = p.start();
        p.bump(K::If);
        cond_expr(p);
        g.complete(p, K::MatchArmGuard);
    }
    let mut block_body = false;
    if p.expect(K::FatArrow) {
        block_body = p.at(K::LBrace);
        expr(p);
        // `=> { … } + 1` is not a block body.
        block_body &= p.kind_at(p.token_pos().wrapping_sub(1)) == Some(K::RBrace);
    }
    m.complete(p, K::MatchArm);
    block_body
}
