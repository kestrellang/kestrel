//! Type expressions.
//!
//! ```text
//! Ty        = '&' 'mutating'? Ty                      // TyRef / TyMutRef
//!           | base ('?' | '??' | 'throws' Ty)*        // TyOptional / TyResult
//! base      = 'some' bound ('and' bound)* ('and' 'not' bound)?   // TySome
//!           | 'any' fnKind? '(' elems ')' '->' Ty     // TyFunction, erased closure
//!           | 'any' ('[' Ty ']')? bound ('and' bound)*           // TyAny; `any` is contextual
//!           | '!'                                     // TyNever
//!           | '_'                                     // TyInferred
//!           | kind '(' elems ')' '->' Ty              // TyFunction with kind
//!           | '@' 'extern' '(' '.' 'C' ')' '(' elems ')' '->' Ty   // C function type
//!           | '(' elems ')' ('->' Ty)?                // TyUnit / grouping / TyTuple / TyFunction
//!           | '[' Ty (':' Ty)? ']'                    // TyArray / TyDictionary
//!           | Path TypeArgumentList?                  // TyPath
//! kind      = 'mutating' | 'consuming'                // bare `consuming` is E813
//! fnKind    = 'mutating' | 'consuming'
//! (`escaping (…) -> R` still parses, reported as E812 so old code gets a fix)
//! typeArg   = Ty | ident '=' Ty                       // TypeArgBinding: `Item = Int64`
//! elem      = 'mutating'? Ty                          // per-param convention
//! ```
//!
//! Every type is wrapped in a `Ty` node around its specific kind. A grouping
//! `(T)` produces just `T`'s node; its parens are tokens of the parent.
//! Path dots must be adjacent to both neighbours (`a.b`, not `a. b`).

use kestrel_syntax_tree::SyntaxKind as K;

use super::{delimited, matching_close};
use crate::core::{CompletedMarker, Parser};
use crate::syntax_error::{SyntaxError, codes};

/// Whether the token at absolute index `idx` touches its predecessor.
pub(super) fn adjacent(p: &Parser<'_>, idx: usize) -> bool {
    p.joined_at(idx)
}

/// Tokens that can begin a type.
pub(super) fn at_type_start(p: &Parser<'_>) -> bool {
    match p.current() {
        Some(K::Mutating | K::Consuming) => at_kinded_fn(p),
        kind => starts_plain_type(kind),
    }
}

/// Does a token of `kind` start a type on its own, without lookahead? Every
/// type start except a kinded function type (`mutating (…) -> …`).
pub(super) fn starts_plain_type(kind: Option<K>) -> bool {
    matches!(
        kind,
        Some(
            K::Ampersand
                | K::Some
                | K::Bang
                | K::Underscore
                | K::LParen
                | K::LBracket
                | K::At
                | K::Identifier
        )
    )
}

/// A full type. Reports "expected type" (and returns `None`) when nothing
/// type-like is at the cursor.
pub(super) fn ty(p: &mut Parser<'_>) -> Option<CompletedMarker> {
    if p.at(K::Ampersand) {
        let m = p.start();
        let r = p.start();
        p.bump(K::Ampersand);
        let kind = if p.eat(K::Mutating) {
            K::TyMutRef
        } else {
            K::TyRef
        };
        ty(p);
        r.complete(p, kind);
        return Some(m.complete(p, K::Ty));
    }
    let mut base = base_ty(p)?;
    loop {
        match p.current() {
            Some(K::Question) => {
                base = wrap(p, base, K::TyOptional, |p| p.bump(K::Question));
            },
            Some(K::QuestionQuestion) => {
                // `T??` is `(T?)?`: one `??` token closes both optionals.
                base = wrap(p, base, K::TyOptional, |_| {});
                base = wrap(p, base, K::TyOptional, |p| p.bump(K::QuestionQuestion));
            },
            Some(K::Throws) => {
                base = wrap(p, base, K::TyResult, |p| {
                    p.bump(K::Throws);
                    ty(p);
                });
            },
            _ => return Some(base),
        }
    }
}

/// Wrap a completed `Ty` as `Ty > kind > (Ty, …)`.
fn wrap(
    p: &mut Parser<'_>,
    inner: CompletedMarker,
    kind: K,
    rest: impl FnOnce(&mut Parser<'_>),
) -> CompletedMarker {
    let m = inner.precede(p);
    rest(p);
    let c = m.complete(p, kind);
    c.precede(p).complete(p, K::Ty)
}

/// The type after `is` / `as?`: a base type with no `?` / `??` / `throws`
/// suffix, so `x as? T ?? d` keeps `??` as the coalescing operator.
pub(super) fn cast_target_ty(p: &mut Parser<'_>) -> Option<CompletedMarker> {
    base_ty(p)
}

fn base_ty(p: &mut Parser<'_>) -> Option<CompletedMarker> {
    match p.current() {
        Some(K::Some) => Some(some_type(p)),
        Some(K::Bang) => Some(leaf(p, K::TyNever, K::Bang)),
        Some(K::Underscore) => Some(leaf(p, K::TyInferred, K::Underscore)),
        Some(K::Mutating | K::Consuming) if at_kinded_fn(p) => Some(kinded_fn(p)),
        Some(K::Identifier) if p.nth_text(0) == "escaping" && at_kinded_fn(p) => Some(kinded_fn(p)),
        Some(K::Identifier) if at_any_fn(p) => Some(any_fn(p)),
        Some(K::Identifier) if at_any_type(p) => Some(any_type(p)),
        Some(K::LParen) => paren_type(p),
        Some(K::At) => Some(c_fn(p)),
        Some(K::LBracket) => Some(array_or_dict(p)),
        Some(K::Identifier) => Some(path_type(p)),
        _ => {
            p.error_expected_what("type");
            None
        },
    }
}

fn leaf(p: &mut Parser<'_>, kind: K, token: K) -> CompletedMarker {
    let m = p.start();
    let inner = p.start();
    p.bump(token);
    inner.complete(p, kind);
    m.complete(p, K::Ty)
}

/// `kind ( … ) ->` at the cursor, where kind is the keyword at the cursor.
fn at_kinded_fn(p: &Parser<'_>) -> bool {
    if !p.nth_at(1, K::LParen) {
        return false;
    }
    let open = p.token_pos() + 1;
    matching_close(p, open).is_some_and(|close| p.kind_at(close + 1) == Some(K::Arrow))
}

/// `(` at the cursor opens a parameter list followed by `->`.
fn at_fn_parens(p: &Parser<'_>) -> bool {
    let open = p.token_pos();
    matching_close(p, open).is_some_and(|close| p.kind_at(close + 1) == Some(K::Arrow))
}

/// `mutating (T) -> R`, or one of the two removed spellings, which still
/// parse whole so the error can name the replacement: `escaping (…) -> R`
/// (E812, now `any`) and a bare `consuming (…) -> R` (E813, which needs a
/// `some` or `any` holder because a one-shot closure cannot be a view).
fn kinded_fn(p: &mut Parser<'_>) -> CompletedMarker {
    let m = p.start();
    let f = p.start();
    let range = p.error_range();
    if p.at(K::Identifier) {
        // contextual `escaping` stays an Identifier token
        p.push_error(SyntaxError::new(
            codes::REMOVED_ESCAPING_KIND,
            "the 'escaping' closure kind was removed; write 'any (…) -> …' for a boxed closure",
            range,
        ));
        p.bump(K::Identifier);
    } else {
        if p.at(K::Consuming) {
            p.push_error(SyntaxError::new(
                codes::CONSUMING_FN_NEEDS_HOLDER,
                "a consuming closure cannot be a view; write 'any consuming (…) -> …' to box it",
                range,
            ));
        }
        p.bump_any();
    }
    fn_params(p);
    p.expect(K::Arrow);
    ty(p);
    f.complete(p, K::TyFunction);
    m.complete(p, K::Ty)
}

/// `@extern(.C) (T) -> R`: a C function type. The convention is an
/// `Attribute` child of the `TyFunction`; only `@extern(.C)` is accepted.
fn c_fn(p: &mut Parser<'_>) -> CompletedMarker {
    let is_extern_c = p.nth_text(1) == "extern"
        && p.nth_at(2, K::LParen)
        && p.nth_at(3, K::Dot)
        && p.nth_text(4) == "C"
        && p.nth_at(5, K::RParen);
    let m = p.start();
    let f = p.start();
    if !is_extern_c {
        p.error_expected_what("`@extern(.C)` (the only convention a function type takes)");
    }
    super::attrs::attribute(p);
    fn_params(p);
    p.expect(K::Arrow);
    ty(p);
    f.complete(p, K::TyFunction);
    m.complete(p, K::Ty)
}

/// `TyList` of a function type: `( 'mutating'? Ty, … )`.
fn fn_params(p: &mut Parser<'_>) {
    let list = p.start();
    if p.at(K::LParen) {
        delimited(p, K::LParen, K::RParen, true, fn_elem);
    } else {
        p.error_expected(&[K::LParen]);
    }
    list.complete(p, K::TyList);
}

/// One element of a parenthesised type list: a `mutating` convention marker
/// unless the `mutating` begins a kinded function type.
fn fn_elem(p: &mut Parser<'_>) -> bool {
    if p.at(K::Mutating) && !at_kinded_fn(p) {
        p.bump(K::Mutating);
    }
    if !at_type_start(p) {
        p.error_expected_what("type");
        return false;
    }
    ty(p).is_some()
}

/// `()`, `(T)`, `(T,)`, `(T, U)`, or `(T) -> R`.
fn paren_type(p: &mut Parser<'_>) -> Option<CompletedMarker> {
    if at_fn_parens(p) {
        let m = p.start();
        let f = p.start();
        fn_params(p);
        p.bump(K::Arrow);
        ty(p);
        f.complete(p, K::TyFunction);
        return Some(m.complete(p, K::Ty));
    }
    if p.nth_at(1, K::RParen) {
        let m = p.start();
        let u = p.start();
        p.bump(K::LParen);
        p.bump(K::RParen);
        u.complete(p, K::TyUnit);
        return Some(m.complete(p, K::Ty));
    }
    // Grouping or tuple: decided by whether a comma follows the first element.
    let m = p.start();
    let tuple = p.start();
    p.bump(K::LParen);
    let first = {
        if p.at(K::Mutating) && !at_kinded_fn(p) {
            p.bump(K::Mutating);
        }
        ty(p)
    };
    if !p.at(K::Comma) {
        // Grouping parens: `Ty > TyParen > ( Ty )`, so the parens belong to
        // a node rather than leaking into whatever holds the type.
        p.expect(K::RParen);
        if first.is_none() {
            tuple.abandon(p);
            m.abandon(p);
            return None;
        }
        tuple.complete(p, K::TyParen);
        return Some(m.complete(p, K::Ty));
    }
    while p.eat(K::Comma) {
        if p.at(K::RParen) {
            break;
        }
        if !fn_elem(p) {
            break;
        }
    }
    p.expect(K::RParen);
    tuple.complete(p, K::TyTuple);
    Some(m.complete(p, K::Ty))
}

/// `[T]` or `[K: V]`.
fn array_or_dict(p: &mut Parser<'_>) -> CompletedMarker {
    let m = p.start();
    let inner = p.start();
    p.bump(K::LBracket);
    ty(p);
    let kind = if p.eat(K::Colon) {
        ty(p);
        K::TyDictionary
    } else {
        K::TyArray
    };
    p.expect(K::RBracket);
    inner.complete(p, kind);
    m.complete(p, K::Ty)
}

/// `Ty > TyPath > Path TypeArgumentList?`.
fn path_type(p: &mut Parser<'_>) -> CompletedMarker {
    path_type_in(p, false)
}

/// [`path_type`]; `allow_bindings` is true only for an `any` bound.
fn path_type_in(p: &mut Parser<'_>, allow_bindings: bool) -> CompletedMarker {
    let m = p.start();
    let tp = p.start();
    type_path(p);
    if p.at(K::LBracket) {
        type_argument_list_in(p, allow_bindings);
    }
    tp.complete(p, K::TyPath);
    m.complete(p, K::Ty)
}

/// `Path` of adjacent-dot identifiers.
fn type_path(p: &mut Parser<'_>) {
    let m = p.start();
    let e = p.start();
    p.expect(K::Identifier);
    e.complete(p, K::PathElement);
    loop {
        let dot = p.token_pos();
        if !(p.at(K::Dot) && p.nth_at(1, K::Identifier) && adjacent(p, dot) && adjacent(p, dot + 1))
        {
            break;
        }
        p.bump(K::Dot);
        let e = p.start();
        p.bump(K::Identifier);
        e.complete(p, K::PathElement);
    }
    m.complete(p, K::Path);
}

/// `TypeArgumentList` of full types: `[Int, [String: T]]`.
pub(super) fn type_argument_list(p: &mut Parser<'_>) {
    type_argument_list_in(p, false);
}

/// [`type_argument_list`]. In an `any` bound an element may also be an
/// associated-type binding `Item = Int64`; elsewhere one is parsed (so the
/// tree stays whole) and reported as E810.
fn type_argument_list_in(p: &mut Parser<'_>, allow_bindings: bool) {
    let m = p.start();
    delimited(p, K::LBracket, K::RBracket, true, |p| {
        if p.at(K::Identifier) && p.nth_at(1, K::Equals) {
            if !allow_bindings {
                let range = p.error_range();
                p.push_error(SyntaxError::new(
                    codes::MISPLACED_ASSOC_BINDING,
                    format!(
                        "associated-type binding '{} = ...' is only allowed in an 'any' bound",
                        p.nth_text(0)
                    ),
                    range,
                ));
            }
            let b = p.start();
            p.bump(K::Identifier);
            p.bump(K::Equals);
            let ok = ty(p).is_some();
            b.complete(p, K::TypeArgBinding);
            return ok;
        }
        if !at_type_start(p) {
            p.error_expected_what("type");
            return false;
        }
        ty(p).is_some()
    });
    m.complete(p, K::TypeArgumentList);
}

/// `any (…) ->`, `any mutating (…) ->` or `any consuming (…) ->` at the
/// cursor: an erased closure type.
fn at_any_fn(p: &Parser<'_>) -> bool {
    if p.nth_text(0) != "any" {
        return false;
    }
    let open = match p.kind_at(p.token_pos() + 1) {
        Some(K::LParen) => p.token_pos() + 1,
        Some(K::Mutating | K::Consuming) if p.nth_at(2, K::LParen) => p.token_pos() + 2,
        _ => return false,
    };
    matching_close(p, open).is_some_and(|close| p.kind_at(close + 1) == Some(K::Arrow))
}

/// `any mutating? consuming? (…) -> R`: a `TyFunction` whose kind tokens are
/// the contextual `any` and the optional calling keyword.
fn any_fn(p: &mut Parser<'_>) -> CompletedMarker {
    let m = p.start();
    let f = p.start();
    p.bump(K::Identifier);
    if !p.eat(K::Consuming) && p.at(K::Mutating) {
        // TODO(closure-types PR 4): `any mutating` lands with the move of
        // erased closures onto the existential path.
        let range = p.error_range();
        p.push_error(SyntaxError::new(
            codes::UNEXPECTED_TOKEN,
            "'any mutating' closures are not supported yet",
            range,
        ));
        p.bump(K::Mutating);
    }
    fn_params(p);
    p.expect(K::Arrow);
    ty(p);
    f.complete(p, K::TyFunction);
    m.complete(p, K::Ty)
}

/// Contextual `any` at the cursor: `any` followed by a bound, or by a
/// bracketed box and then a bound. Anything else (`any(where:)`, a type
/// named `any`) is an ordinary identifier.
fn at_any_type(p: &Parser<'_>) -> bool {
    if p.nth_text(0) != "any" {
        return false;
    }
    if p.nth_at(1, K::Identifier) {
        return true;
    }
    if !p.nth_at(1, K::LBracket) {
        return false;
    }
    let open = p.token_pos() + 1;
    matching_close(p, open).is_some_and(|close| p.kind_at(close + 1) == Some(K::Identifier))
}

/// `any P and Q` or `any[Box] P and Q`.
fn any_type(p: &mut Parser<'_>) -> CompletedMarker {
    let m = p.start();
    let a = p.start();
    p.bump(K::Identifier);
    if p.at(K::LBracket) {
        type_argument_list(p);
    }
    any_bound(p);
    while p.eat(K::And) {
        any_bound(p);
    }
    a.complete(p, K::TyAny);
    m.complete(p, K::Ty)
}

/// `some P and Q and not Copyable and not Sized`: negative bounds trail
/// the positive ones.
fn some_type(p: &mut Parser<'_>) -> CompletedMarker {
    let m = p.start();
    let s = p.start();
    p.bump(K::Some);
    some_bound(p);
    while p.at(K::And) {
        if p.nth_at(1, K::Not) {
            p.bump(K::And);
            let n = p.start();
            p.bump(K::Not);
            some_bound(p);
            n.complete(p, K::NegativeConformance);
            continue;
        }
        p.bump(K::And);
        some_bound(p);
    }
    s.complete(p, K::TySome);
    m.complete(p, K::Ty)
}

fn some_bound(p: &mut Parser<'_>) {
    if at_fn_bound(p) {
        fn_bound(p);
        return;
    }
    if !p.at(K::Identifier) {
        p.error_expected_what("protocol");
        return;
    }
    path_type(p);
}

/// A function-type bound at the cursor: `(…) -> R`, `mutating (…) -> R` or
/// `consuming (…) -> R`, as in `some (Int64) -> Int64` (sugar for the
/// calling protocols).
pub(super) fn at_fn_bound(p: &Parser<'_>) -> bool {
    match p.current() {
        Some(K::LParen) => at_fn_parens(p),
        Some(K::Mutating | K::Consuming) => at_kinded_fn(p),
        _ => false,
    }
}

/// A function-type bound: a `TyFunction` whose optional calling keyword
/// says which calling protocol it names. Unlike a bare `consuming (…) -> R`
/// type, `consuming` is fine here: the bound is a generic, not a view.
pub(super) fn fn_bound(p: &mut Parser<'_>) -> CompletedMarker {
    let m = p.start();
    let f = p.start();
    if p.at(K::Mutating) || p.at(K::Consuming) {
        p.bump_any();
    }
    fn_params(p);
    p.expect(K::Arrow);
    ty(p);
    f.complete(p, K::TyFunction);
    m.complete(p, K::Ty)
}

/// A protocol bound of `any`, which may pin associated types.
fn any_bound(p: &mut Parser<'_>) {
    if !p.at(K::Identifier) {
        p.error_expected_what("protocol");
        return;
    }
    path_type_in(p, true);
}

/// Speculatively parse `[types]` after an expression path segment. Returns
/// whether it parsed cleanly; on failure nothing is consumed or reported.
pub(super) fn try_type_argument_list(p: &mut Parser<'_>) -> bool {
    let cp = p.checkpoint();
    type_argument_list(p);
    if p.has_errors_since(&cp) {
        p.rollback(cp);
        return false;
    }
    true
}
