//! Desugaring helpers: operators, for-loops, while, try/throw, unwrap,
//! interpolated strings.
//!
//! Each desugaring function takes AST-level inputs and produces HIR nodes.
//! Protocol entities are resolved via ResolveBuiltin (entity IDs, not strings).

use kestrel_ast::{BinaryOp, CompoundAssignOp, PostfixOp, UnaryOp};
use kestrel_hir::Builtin;
use kestrel_hir::body::*;
use kestrel_name_res::ResolveBuiltin;
use kestrel_reporting::{Diagnostic, Label};
use kestrel_span::Span;
use kestrel_syntax_tree::{SyntaxElement, SyntaxKind, SyntaxNode};

use crate::ctx::LowerCtx;
use crate::syntax::{BlockSyntax, Cond, ExprSrc, PatSrc, expr_children, first_expr, token};

/// The method each string-interpolation hole calls on the accumulator. A
/// language-defined hook name (like an operator's spelling), not a lang-item
/// lookup: accumulators declare their own overloads of it.
const INTERPOLATION_HOOK: &str = "appendInterpolation";

/// True if `expr` is syntactically shaped like a place expression (an
/// expression that could appear on the LHS of `=`/`+=`). Conservative —
/// rejects literals, calls, blocks, control-flow expressions, etc. and
/// accepts paths (which may resolve to bindings or fields), member access,
/// tuple indexing, and parenthesized place expressions.
///
/// This is a syntactic check used by `desugar_compound_assign`. Mutability
/// of the resolved binding is enforced later by the assignment analyzer.
pub(crate) fn is_place_syntax(expr: &SyntaxNode) -> bool {
    match expr.kind() {
        SyntaxKind::ExprPath | SyntaxKind::ExprTupleIndex => true,
        // `unsafe p.value += 1`: the prefix marks a region, the place is its operand.
        SyntaxKind::ExprGrouping | SyntaxKind::ExprUnsafe => first_expr(expr)
            .map(|inner| crate::syntax::unwrap_expr(&inner))
            .is_some_and(|inner| is_place_syntax(&inner)),
        _ => false,
    }
}

/// One piece of an interpolated string.
enum StringPart {
    /// Decoded literal text.
    Literal(String),
    /// `\(expr)` or `\(expr:spec)`.
    Hole {
        expr: ExprSrc,
        format: Option<String>,
    },
}

impl LowerCtx<'_> {
    // ===== Binary operators =====

    /// Desugar a binary op where lhs/rhs are already lowered HirExprIds.
    /// Used by Pratt parser which lowers operands before combining them.
    pub(crate) fn desugar_binary_hir(
        &mut self,
        op: BinaryOp,
        lhs: HirExprId,
        rhs: HirExprId,
        span: &Span,
    ) -> HirExprId {
        // Short-circuit ops wrap RHS in a closure
        if let Some(op_req) = lookup_short_circuit_op(&op) {
            let rhs_closure = self.alloc_expr(HirExpr::Closure {
                params: Vec::new(),
                body: HirBlock {
                    stmts: Vec::new(),
                    tail_expr: Some(rhs),
                },
                span: span.clone(),
            });
            if let Some(protocol) = self.resolve_builtin(op_req.protocol) {
                return self.operator_call(op_req, protocol, lhs, vec![rhs_closure], span);
            }
            self.emit_missing_operator_diagnostic(&op, span);
            return self.alloc_expr(HirExpr::Error { span: span.clone() });
        }

        // Regular binary op
        if let Some(op_req) = lookup_binary_op(&op)
            && let Some(protocol) = self.resolve_builtin(op_req.protocol)
        {
            return self.operator_call(op_req, protocol, lhs, vec![rhs], span);
        }

        self.emit_missing_operator_diagnostic(&op, span);
        self.alloc_expr(HirExpr::Error { span: span.clone() })
    }

    // ===== Unary operators =====

    /// Desugar a unary operator to a ProtocolCall.
    pub(crate) fn desugar_unary_op(
        &mut self,
        op: &UnaryOp,
        operand: &ExprSrc,
        span: &Span,
    ) -> HirExprId {
        // +x is identity
        if *op == UnaryOp::Pos {
            return self.lower_expr_src(operand);
        }

        // Prefix `&`/`&mutating` parse but are not free-standing expressions:
        // a borrow expression is legal only as a `let` initializer (named ref
        // binding — that path intercepts before this desugar).
        if matches!(op, UnaryOp::Borrow | UnaryOp::BorrowMutating) {
            self.lower_expr_src(operand); // still lower for downstream diags
            self.ctx.accumulate(
                Diagnostic::error()
                    .with_code("E488")
                    .with_message("a borrow expression is only allowed as a `let` initializer")
                    .with_labels(vec![Label::primary(span.file_id, span.range())])
                    .with_notes(vec![
                        "arguments borrow by signature: a parameter `x: T` already borrows, \
                         `mutating x: T` mutably borrows"
                            .to_string(),
                        "to hold this borrow, name it first: `let r = &…;`".to_string(),
                    ]),
            );
            return self.alloc_expr(HirExpr::Error { span: span.clone() });
        }

        let lowered_operand = self.lower_expr_src(operand);

        if let Some(op_req) = lookup_unary_op(op)
            && let Some(protocol) = self.resolve_builtin(op_req.protocol)
        {
            return self.operator_call(op_req, protocol, lowered_operand, Vec::new(), span);
        }

        self.ctx.accumulate(
            Diagnostic::error()
                .with_code("E122")
                .with_message(format!(
                    "unsupported unary operator '{}'",
                    unary_op_symbol(op)
                ))
                .with_labels(vec![Label::primary(span.file_id, span.range())])
                .with_notes(vec!["is the standard library imported?".to_string()]),
        );
        self.alloc_expr(HirExpr::Error { span: span.clone() })
    }

    // ===== Postfix operators =====

    /// Desugar a postfix operator to a ProtocolCall (e.g. `x..` → `x.rangeFrom()`).
    pub(crate) fn desugar_postfix_op(
        &mut self,
        op: &PostfixOp,
        operand: &ExprSrc,
        span: &Span,
    ) -> HirExprId {
        let lowered_operand = self.lower_expr_src(operand);

        if let Some(op_req) = lookup_postfix_op(op)
            && let Some(protocol) = self.resolve_builtin(op_req.protocol)
        {
            return self.operator_call(op_req, protocol, lowered_operand, Vec::new(), span);
        }

        self.ctx.accumulate(
            Diagnostic::error()
                .with_code("E124")
                .with_message(format!(
                    "unsupported postfix operator '{}'",
                    postfix_op_symbol(op)
                ))
                .with_labels(vec![Label::primary(span.file_id, span.range())])
                .with_notes(vec!["is the standard library imported?".to_string()]),
        );
        self.alloc_expr(HirExpr::Error { span: span.clone() })
    }

    // ===== Compound assignment =====

    /// Desugar compound assignment (+=, -=, etc.) to a ProtocolCall, wrapped
    /// in a `SugarKind::CompoundAssign` Sugar node.
    ///
    /// Compound-assign requires the LHS to be a place expression. Inference
    /// can't detect this — `5.addAssign(1)` is type-correct on its own — so
    /// we check the AST shape here and emit `HirExpr::Error` for the inner
    /// when the LHS isn't assignable. The Sugar wrapper is emitted in both
    /// the success and failure paths so downstream consumers see a uniform
    /// shape.
    pub(crate) fn desugar_compound_assign(
        &mut self,
        lhs: &ExprSrc,
        op: &CompoundAssignOp,
        rhs: &ExprSrc,
        span: &Span,
    ) -> HirExprId {
        // AST-level place check: compound-assign requires a settable LHS.
        // Detected shapes are syntactic; deeper validity (mutability of the
        // resolved binding) is checked later by the assignment analyzer once
        // the desugared `addAssign` is treated as a write to its receiver.
        // Call-shaped LHS is admitted TENTATIVELY: a call returning
        // `&mutating T` (`arr.mutableAt(index: i) += v`) is a writable place,
        // but only the typed layer can tell it apart from a temporary — the
        // assignment analyzer rejects the non-ref ones.
        let lhs_node = lhs.inner();
        let call_shaped = lhs_node.as_ref().is_some_and(|n| {
            let n = match n.kind() {
                SyntaxKind::ExprUnsafe => first_expr(n).map(|i| crate::syntax::unwrap_expr(&i)),
                _ => Some(n.clone()),
            };
            n.is_some_and(|n| n.kind() == SyntaxKind::ExprCall)
        });
        if !lhs_node.as_ref().is_some_and(is_place_syntax) && !call_shaped {
            self.ctx.accumulate(
                Diagnostic::error()
                    .with_code("E213")
                    .with_message("left-hand side of compound assignment is not assignable")
                    .with_labels(vec![Label::primary(span.file_id, span.range())]),
            );
            let err = self.alloc_expr(HirExpr::Error { span: span.clone() });
            return self.alloc_expr(HirExpr::Sugar {
                kind: SugarKind::CompoundAssign,
                inner: err,
                span: span.clone(),
            });
        }

        let lowered_lhs = self.lower_expr_src(lhs);
        let lowered_rhs = self.lower_expr_src(rhs);

        if let Some(op_req) = lookup_compound_assign_op(op)
            && let Some(protocol) = self.resolve_builtin(op_req.protocol)
        {
            let pcall = self.operator_call(op_req, protocol, lowered_lhs, vec![lowered_rhs], span);
            return self.alloc_expr(HirExpr::Sugar {
                kind: SugarKind::CompoundAssign,
                inner: pcall,
                span: span.clone(),
            });
        }

        self.ctx.accumulate(
            Diagnostic::error()
                .with_code("E126")
                .with_message(format!(
                    "unsupported compound assignment operator '{}'",
                    compound_assign_op_symbol(op)
                ))
                .with_labels(vec![Label::primary(span.file_id, span.range())])
                .with_notes(vec!["is the standard library imported?".to_string()]),
        );
        let err = self.alloc_expr(HirExpr::Error { span: span.clone() });
        self.alloc_expr(HirExpr::Sugar {
            kind: SugarKind::CompoundAssign,
            inner: err,
            span: span.clone(),
        })
    }

    // ===== While → Loop =====

    /// Desugar `while condition { body }` → `loop { if condition {} else { break }; body }`
    ///
    /// We use `if cond {} else { break }` instead of `if !cond { break }` to avoid
    /// requiring the condition type to conform to the Not protocol. This matches lib1
    /// where while conditions only need Bool or BooleanConditional, not Not.
    pub(crate) fn desugar_while(
        &mut self,
        label: Option<&str>,
        condition: &ExprSrc,
        while_body: &BlockSyntax,
        span: &Span,
    ) -> HirExprId {
        let lowered_cond = self.lower_expr_src(condition);
        self.while_conditions.push(lowered_cond);

        let break_expr = self.alloc_expr(HirExpr::Break {
            label: label.map(|l| l.to_string()),
            span: span.clone(),
        });

        // if condition {} else { break } — condition true = continue, false = break
        let if_break = self.alloc_expr(HirExpr::If {
            condition: lowered_cond,
            then_body: HirBlock {
                stmts: Vec::new(),
                tail_expr: None,
            },
            else_body: Some(HirBlock {
                stmts: Vec::new(),
                tail_expr: Some(break_expr),
            }),
            span: span.clone(),
        });

        let if_break_stmt = self.alloc_stmt(HirStmt::Expr {
            expr: if_break,
            span: span.clone(),
        });

        // Lower while body (push loop label so break/continue can validate)
        self.push_loop(label);
        let lowered_body = self.lower_block(while_body);
        self.pop_loop();

        // Build loop body: if_break + body statements
        let mut loop_stmts = vec![if_break_stmt];
        loop_stmts.extend(lowered_body.stmts);

        self.alloc_expr(HirExpr::Loop {
            label: label.map(|l| l.to_string()),
            body: HirBlock {
                stmts: loop_stmts,
                tail_expr: lowered_body.tail_expr,
            },
            span: span.clone(),
        })
    }

    /// Desugar `while let conditions { body }` → `loop { match ... }`.
    ///
    /// For the common single-`let` case, lower to:
    /// ```text
    /// loop {
    ///     match value {
    ///         pattern => { body }
    ///         _       => break
    ///     }
    /// }
    /// ```
    /// This puts the body **inside** the matching arm, so the move-check
    /// dataflow doesn't lose the binding-then-use correlation through a
    /// merge with the unmatched arm. The previous shape
    /// (`loop { if !cond { break }; body }` where `cond` was a
    /// `match v { pat => true, _ => false }`) joined the two arms before
    /// the body, leaving the bound variable `MaybeInit` at the body's
    /// reads — a flood of false-positive E501s in stdlib iterator code
    /// (`Iterator.fold`, `Set.min`, `Array.appendFrom`, etc.).
    ///
    /// For multi-condition while-let (`while let .Some(x) = a, x > 0 { … }`)
    /// the dataflow-friendly shape is harder to express, so we fall back
    /// to the if-break-merge desugaring for those.
    pub(crate) fn desugar_while_let(
        &mut self,
        label: Option<&str>,
        conditions: &[Cond],
        while_body: &BlockSyntax,
        span: &Span,
    ) -> HirExprId {
        // Single-`let` shape: lower to `loop { match v { pat => body, _ => break } }`
        // — same structure as `desugar_for_loop`. No CFG merge before the body,
        // so the move-check dataflow keeps the binding-then-use correlation.
        if conditions.len() == 1
            && let Cond::Let { pat, value } = &conditions[0]
        {
            return self.desugar_while_let_single(label, pat, value, while_body, span);
        }

        self.desugar_while_let_chain(label, conditions, while_body, span)
    }

    /// Single-let shape: `while let pat = value { body }` →
    /// `loop { match value { pat => body, _ => break } }`. The body lives
    /// inside the matching arm, so the move-check dataflow sees `pat`'s
    /// bindings as `DefinitelyInit` at the body without a merge.
    fn desugar_while_let_single(
        &mut self,
        label: Option<&str>,
        pattern: &PatSrc,
        value: &ExprSrc,
        while_body: &BlockSyntax,
        span: &Span,
    ) -> HirExprId {
        let lowered_value = self.lower_let_value(value);

        // Pattern bindings are visible inside the loop body but not after.
        self.push_scope();
        let lowered_pat = self.lower_pat(pattern);

        // Lower body inside the same scope as the pattern bindings, with
        // the loop label in scope so `break` / `continue` can validate.
        self.push_loop(label);
        let lowered_body = self.lower_block(while_body);
        self.pop_loop();
        self.pop_scope();

        let body_expr = self.alloc_expr(HirExpr::Block {
            body: lowered_body,
            span: span.clone(),
            own_scope: false,
        });

        let wildcard_pat = self.alloc_pat(HirPat::Wildcard { span: span.clone() });
        let break_expr = self.alloc_expr(HirExpr::Break {
            label: label.map(|l| l.to_string()),
            span: span.clone(),
        });

        let match_expr = self.alloc_expr(HirExpr::Match {
            scrutinee: lowered_value,
            arms: vec![
                HirMatchArm {
                    pattern: lowered_pat,
                    guard: None,
                    body: body_expr,
                },
                HirMatchArm {
                    pattern: wildcard_pat,
                    guard: None,
                    body: break_expr,
                },
            ],
            source: MatchSource::WhileLet,
            span: span.clone(),
        });

        let match_stmt = self.alloc_stmt(HirStmt::Expr {
            expr: match_expr,
            span: span.clone(),
        });

        self.alloc_expr(HirExpr::Loop {
            label: label.map(|l| l.to_string()),
            body: HirBlock {
                stmts: vec![match_stmt],
                tail_expr: None,
            },
            span: span.clone(),
        })
    }

    /// Multi-condition while-let — `while let .Some(x) = a, let .Some(y) = b
    /// { … }` and friends. Lowers to `loop { match a { .Some(x) => match b {
    /// .Some(y) => { body }, _ => break }, _ => break } }` via the shared
    /// condition chain, so every `let` binding stays in scope in the body under
    /// OSSA (success = one iteration of the body, fail = break out of the loop).
    /// The old `loop { if !cond { break }; body }` shape routed the patterns
    /// through the boolean-AND `lower_if_conditions` path, which dropped the
    /// bindings and tripped OSSA verification (issue #126's while-let twin).
    fn desugar_while_let_chain(
        &mut self,
        label: Option<&str>,
        conditions: &[Cond],
        while_body: &BlockSyntax,
        span: &Span,
    ) -> HirExprId {
        // Success: run the body for one iteration (inside the pattern scopes so
        // the bindings are visible, with the loop label in scope for
        // break/continue). Fail: break out of the loop.
        let mut on_success = |this: &mut Self| {
            this.push_loop(label);
            let lowered_body = this.lower_block(while_body);
            this.pop_loop();
            this.alloc_expr(HirExpr::Block {
                body: lowered_body,
                span: span.clone(),
                own_scope: false,
            })
        };
        let mut on_fail = |this: &mut Self| {
            this.alloc_expr(HirExpr::Break {
                label: label.map(|l| l.to_string()),
                span: span.clone(),
            })
        };
        let match_expr = self.lower_condition_chain(
            conditions,
            MatchSource::WhileLet,
            span,
            &mut on_success,
            &mut on_fail,
        );

        let match_stmt = self.alloc_stmt(HirStmt::Expr {
            expr: match_expr,
            span: span.clone(),
        });

        self.alloc_expr(HirExpr::Loop {
            label: label.map(|l| l.to_string()),
            body: HirBlock {
                stmts: vec![match_stmt],
                tail_expr: None,
            },
            span: span.clone(),
        })
    }

    // ===== For → Loop + iterator protocol =====

    /// Desugar `for pattern in iterable { body }` to:
    /// ```text
    /// let $seq = iterable           // only for a temporary (see below)
    /// let $iter = iterable.iter()   // via Iterable protocol — or the
    ///                               // iterable itself if it is an Iterator
    ///                               // (decided by inference)
    /// loop {
    ///     match $iter.next() {       // via Iterator protocol
    ///         .Some(pattern) => { body }
    ///         .None => break
    ///     }
    /// }
    /// ```
    pub(crate) fn desugar_for_loop(
        &mut self,
        label: Option<&str>,
        pattern: &PatSrc,
        iterable: &ExprSrc,
        for_body: &BlockSyntax,
        span: &Span,
    ) -> HirExprId {
        let mut lowered_iterable = self.lower_expr_src(iterable);

        // $iter = iterable.iter() via Iterable protocol.
        // If the IterableProtocol builtin isn't available (e.g. tests with
        // `stdlib: false`), `for ... in` cannot work — emit the user-language
        // diagnostic mentioning the protocol name and short-circuit to a
        // Sugar-wrapped Error so downstream inference absorbs silently.
        let Some(iter_protocol) = self.resolve_builtin(Builtin::IterableProtocol) else {
            self.ctx.accumulate(
                Diagnostic::error()
                    .with_code("E127")
                    .with_message("`for` loop requires the `Iterable` protocol")
                    .with_labels(vec![Label::primary(span.file_id, span.range())])
                    .with_notes(vec!["is the standard library imported?".to_string()]),
            );
            let err = self.alloc_expr(HirExpr::Error { span: span.clone() });
            return self.alloc_expr(HirExpr::Sugar {
                kind: SugarKind::ForLoop,
                inner: err,
                span: span.clone(),
            });
        };
        // `iter()` borrows its receiver and the iterator may point into it, so
        // a TEMPORARY iterable (`for k in makeDict()`) must outlive the loop:
        // bind it to a hidden local scoped to the loop block. A place
        // (local, global, field chain) is borrowed where it lives — binding
        // it would move or copy the user's value.
        let mut stmts = Vec::new();
        // (Syntactic: a computed property reads like a field, so it counts as
        // a place and is not kept alive — fine unless its value's iterator
        // points into the temporary.)
        let is_place = self.is_place_expr(lowered_iterable)
            || matches!(self.exprs[lowered_iterable], HirExpr::Def(..));
        if !is_place {
            let seq_local = self.define_local("$seq", false, span.clone());
            stmts.push(self.alloc_stmt(HirStmt::Let {
                local: seq_local,
                ty: None,
                value: Some(lowered_iterable),
                span: span.clone(),
            }));
            lowered_iterable = self.alloc_expr(HirExpr::Local(seq_local, span.clone()));
        }
        let Some(iter_method) =
            self.require_builtin(Builtin::IterableIterMethod, "`for` loop", span)
        else {
            return self.error_sugar(SugarKind::ForLoop, span);
        };
        let iterate_call = self.alloc_expr(HirExpr::ProtocolCall {
            requirement: Some(iter_method),
            from_operator: false,
            receiver: lowered_iterable,
            protocol: iter_protocol,
            method: self.member_name(iter_method),
            type_args: None,
            args: Vec::new(),
            span: span.clone(),
        });

        let iter_local = self.define_local("$iter", true, span.clone());
        let iter_let = self.alloc_stmt(HirStmt::Let {
            local: iter_local,
            ty: None,
            value: Some(iterate_call),
            span: span.clone(),
        });

        // $iter.next() via the Iterator protocol's tagged requirement.
        let (Some(protocol), Some(next_method)) = (
            self.require_builtin(Builtin::IteratorProtocol, "`for` loop", span),
            self.require_builtin(Builtin::IteratorNextMethod, "`for` loop", span),
        ) else {
            return self.error_sugar(SugarKind::ForLoop, span);
        };
        let iter_ref = self.alloc_expr(HirExpr::Local(iter_local, span.clone()));
        let next_call = self.alloc_expr(HirExpr::ProtocolCall {
            requirement: Some(next_method),
            from_operator: false,
            receiver: iter_ref,
            protocol,
            method: self.member_name(next_method),
            type_args: None,
            args: Vec::new(),
            span: span.clone(),
        });

        // Pattern for .Some(pattern)
        self.push_scope();
        let lowered_pat = self.lower_pat(pattern);
        let some_pat = self.lang_case_pat(
            Builtin::OptionalSomeCase,
            vec![HirPatArg {
                label: None,
                pattern: lowered_pat,
            }],
            "`for` loop",
            span,
        );

        // Lower for body (push loop label so break/continue can validate)
        self.push_loop(label);
        let lowered_for_body = self.lower_block(for_body);
        self.pop_loop();
        self.pop_scope();

        // Wrap the for-body as a block expression so all statements are reachable
        let body_expr = self.alloc_expr(HirExpr::Block {
            body: lowered_for_body,
            span: span.clone(),
            own_scope: false,
        });

        // .None => break
        let none_pat =
            self.lang_case_pat(Builtin::OptionalNoneCase, Vec::new(), "`for` loop", span);
        let break_expr = self.alloc_expr(HirExpr::Break {
            label: label.map(|l| l.to_string()),
            span: span.clone(),
        });

        // match $iter.next() { .Some(pat) => body, .None => break }
        let match_expr = self.alloc_expr(HirExpr::Match {
            scrutinee: next_call,
            arms: vec![
                HirMatchArm {
                    pattern: some_pat,
                    guard: None,
                    body: body_expr,
                },
                HirMatchArm {
                    pattern: none_pat,
                    guard: None,
                    body: break_expr,
                },
            ],
            source: MatchSource::ForLoop,
            span: span.clone(),
        });

        let match_stmt = self.alloc_stmt(HirStmt::Expr {
            expr: match_expr,
            span: span.clone(),
        });

        // Iterator created once before the loop, match runs each iteration
        let loop_expr = self.alloc_expr(HirExpr::Loop {
            label: label.map(|l| l.to_string()),
            body: HirBlock {
                stmts: vec![match_stmt],
                tail_expr: None,
            },
            span: span.clone(),
        });

        // Wrap in a block: { [let $seq = ..;] let $iter = iterable.iter(); loop { ... } }
        // `$iter` stays the LAST let — `mark_sugar_primary` finds it there.
        stmts.push(iter_let);
        let block_expr = self.alloc_expr(HirExpr::Block {
            body: HirBlock {
                stmts,
                tail_expr: Some(loop_expr),
            },
            span: span.clone(),
            // A drop scope: `$iter` and `$seq` drop when the loop exits,
            // where the borrow checker already takes them to end. Living to
            // the function's end ran an iterator's deinit after code that
            // follows the loop, past the life of what it borrows.
            own_scope: true,
        });

        // Mark the desugared subtree with a Sugar wrapper so post-typing
        // analyzers and inference's primary-constraint emission can recognize
        // the user-facing `for` construct without re-deriving from protocol id.
        self.alloc_expr(HirExpr::Sugar {
            kind: SugarKind::ForLoop,
            inner: block_expr,
            span: span.clone(),
        })
    }

    // ===== Try / Throw / Unwrap =====

    /// Desugar `try operand` to:
    /// ```text
    /// match operand {
    ///     .Ok($v) => $v,
    ///     .Err($e) => return .Err($e)
    /// }
    /// ```
    /// Desugar `try operand` using the Tryable protocol:
    ///
    /// ```text
    /// match operand.tryExtract() {
    ///     .Continue($value) => $value,
    ///     .Break($early) => return .fromResidual($early)
    /// }
    /// ```
    ///
    /// `tryExtract()` is a ProtocolCall on Tryable, returning ControlFlow[Output, Early].
    /// `.fromResidual($early)` is an ImplicitMember bound to the tagged
    /// `FromResidual` requirement, called with Self = the function's return
    /// type (which must conform to `FromResidual[Early]`). Every piece is a
    /// tagged lang item; a missing one is E128/E159, never a by-name guess.
    pub(crate) fn desugar_try(&mut self, operand: &ExprSrc, span: &Span) -> HirExprId {
        let lowered_operand = self.lower_expr_src(operand);

        // Try requires the Tryable protocol. Without it (e.g. tests with
        // `stdlib: false`) the desugaring would produce a malformed match
        // whose .Ok/.Err arms cascade into "implicit member not found"
        // errors. Emit the user-language Tryable diagnostic directly and
        // return Sugar wrapping HirExpr::Error so downstream absorbs.
        let Some(try_protocol) = self.resolve_builtin(Builtin::TryableProtocol) else {
            self.ctx.accumulate(
                Diagnostic::error()
                    .with_code("E128")
                    .with_message("`try` expression requires the `Tryable` protocol")
                    .with_labels(vec![Label::primary(span.file_id, span.range())])
                    .with_notes(vec!["is the standard library imported?".to_string()]),
            );
            let err = self.alloc_expr(HirExpr::Error { span: span.clone() });
            return self.alloc_expr(HirExpr::Sugar {
                kind: SugarKind::Try,
                inner: err,
                span: span.clone(),
            });
        };
        let (Some(try_extract), Some(from_residual)) = (
            self.require_builtin(Builtin::TryExtractMethod, "`try` expression", span),
            self.require_builtin(Builtin::FromResidualMethod, "`try` expression", span),
        ) else {
            return self.error_sugar(SugarKind::Try, span);
        };
        let scrutinee = self.alloc_expr(HirExpr::ProtocolCall {
            requirement: Some(try_extract),
            from_operator: false,
            receiver: lowered_operand,
            protocol: try_protocol,
            method: self.member_name(try_extract),
            type_args: None,
            args: vec![],
            span: span.clone(),
        });

        // .Continue($value) => $value
        let value_local = self.define_local("$try_value", false, span.clone());
        let value_binding = self.alloc_pat(HirPat::Binding {
            local: value_local,
            by_ref: None,
            span: span.clone(),
        });
        let continue_pat = self.lang_case_pat(
            Builtin::ControlFlowContinueCase,
            vec![HirPatArg {
                label: None,
                pattern: value_binding,
            }],
            "`try` expression",
            span,
        );
        let continue_body = self.alloc_expr(HirExpr::Local(value_local, span.clone()));

        // .Break($early) => return .fromResidual($early)
        let early_local = self.define_local("$try_early", false, span.clone());
        let early_binding = self.alloc_pat(HirPat::Binding {
            local: early_local,
            by_ref: None,
            span: span.clone(),
        });
        let break_pat = self.lang_case_pat(
            Builtin::ControlFlowBreakCase,
            vec![HirPatArg {
                label: None,
                pattern: early_binding,
            }],
            "`try` expression",
            span,
        );
        let early_ref = self.alloc_expr(HirExpr::Local(early_local, span.clone()));

        // .fromResidual($early): a call to the `@builtin(.FromResidualMethod)`
        // requirement with Self = the function's return type, so inference
        // checks `Return: FromResidual[typeof $early]` and mono picks that
        // conformance — never a by-name lookup among the return type's statics.
        // The requirement's single param is positional: no label.
        let return_value = self.alloc_expr(HirExpr::ImplicitMember {
            owner: None,
            name: self.member_name(from_residual),
            args: Some(vec![HirCallArg {
                trailing_closure: false,
                label: None,
                value: early_ref,
            }]),
            requirement: Some(from_residual),
            span: span.clone(),
        });
        let return_early = self.alloc_expr(HirExpr::Return {
            value: Some(return_value),
            span: span.clone(),
        });

        let match_expr = self.alloc_expr(HirExpr::Match {
            scrutinee,
            arms: vec![
                HirMatchArm {
                    pattern: continue_pat,
                    guard: None,
                    body: continue_body,
                },
                HirMatchArm {
                    pattern: break_pat,
                    guard: None,
                    body: return_early,
                },
            ],
            source: MatchSource::TryOp,
            span: span.clone(),
        });

        // Sugar wrapper marks the user-facing `try` so cascade suppression
        // can fire a single Tryable-conformance error in place of the
        // synthesized `tryExtract` Member + `.Continue`/`.fromResidual`
        // ImplicitMember failures inside `inner`.
        self.alloc_expr(HirExpr::Sugar {
            kind: SugarKind::Try,
            inner: match_expr,
            span: span.clone(),
        })
    }

    /// Desugar `throw value` → `Sugar { Throw, return .Err(value) }`
    ///
    /// If `value` already lowered to `HirExpr::Error` (e.g. parser recovered
    /// from `throw\n}`), short-circuit to `HirExpr::Error` so inference
    /// doesn't cascade — without this the `.Err` member resolution fires
    /// and reports a confusing follow-up like "implicit member '.Err' not
    /// found on Error".
    pub(crate) fn desugar_throw(&mut self, value: &ExprSrc, span: &Span) -> HirExprId {
        let lowered_value = self.lower_expr_src(value);

        if matches!(&self.exprs[lowered_value], HirExpr::Error { .. }) {
            return self.alloc_expr(HirExpr::Error { span: span.clone() });
        }

        let err_wrap =
            self.lang_case_value(Builtin::ResultErrCase, Some(lowered_value), "`throw`", span);

        let ret = self.alloc_expr(HirExpr::Return {
            value: Some(err_wrap),
            span: span.clone(),
        });
        self.alloc_expr(HirExpr::Sugar {
            kind: SugarKind::Throw,
            inner: ret,
            span: span.clone(),
        })
    }

    // `operand!` (force-unwrap) desugars to a ProtocolCall via
    // `desugar_postfix_op` + the `POSTFIX_OP_PROTOCOLS` table
    // (`ForceUnwrap.forceUnwrap`), exactly like postfix `..`.

    // ===== Interpolated strings =====

    /// Desugar `"hello \(name)!"` to an accumulator sequence, `R` being the
    /// literal's type (inferred; defaults to `String`):
    /// ```text
    /// {
    ///     var $dsi = .init(literalCapacity: 7, interpolationCount: 1)  // Interpolatable.init, Self = R.Interpolation
    ///     $dsi.appendLiteral("hello ")                                 // Interpolatable.appendLiteral
    ///     $dsi.appendInterpolation(name)                               // plain method call
    ///     $dsi.appendLiteral("!")
    ///     .init(interpolation: $dsi)                                   // ExpressibleByStringInterpolation.init, Self = R
    /// }
    /// ```
    /// Every call but `appendInterpolation` names its `@builtin` requirement.
    /// `appendInterpolation` is not a requirement: each accumulator declares
    /// its own overloads (which hole types it accepts, format options or not).
    pub(crate) fn desugar_interpolated_string(
        &mut self,
        node: &SyntaxNode,
        span: &Span,
    ) -> HirExprId {
        let parts = interpolated_string_parts(node, span, self.file_id);
        let parts = parts.as_slice();
        // Empty interpolated string → plain empty string literal
        if parts.is_empty() {
            return self.alloc_expr(HirExpr::Literal {
                value: HirLiteral::String {
                    value: String::new(),
                    escape_errors: Vec::new(),
                },
                span: span.clone(),
            });
        }

        // The three requirements the sequence calls; `Interpolatable` is the
        // protocol of the accumulator ones.
        let append_literal = self.resolve_builtin(Builtin::InterpolatableAppendLiteral);
        let requirements = (
            self.resolve_builtin(Builtin::InterpolatableInit),
            append_literal,
            append_literal.and_then(|m| self.ctx.parent_of(m)),
            self.resolve_builtin(Builtin::StringInterpolationInit),
        );
        let (Some(acc_init), Some(append_literal), Some(interpolatable), Some(finish)) =
            requirements
        else {
            self.ctx.accumulate(
                Diagnostic::error()
                    .with_code("E129")
                    .with_message("string interpolation requires the standard library")
                    .with_labels(vec![Label::primary(span.file_id, span.range())]),
            );
            let err = self.alloc_expr(HirExpr::Error { span: span.clone() });
            return self.alloc_expr(HirExpr::Sugar {
                kind: SugarKind::StringInterpolation,
                inner: err,
                span: span.clone(),
            });
        };

        // Pre-compute capacity hints
        let mut literal_capacity: i64 = 0;
        let mut interpolation_count: i64 = 0;
        for part in parts {
            match part {
                StringPart::Literal(text) => literal_capacity += text.len() as i64,
                StringPart::Hole { .. } => interpolation_count += 1,
            }
        }

        let mut stmts: Vec<HirStmtId> = Vec::new();

        // var $dsi = .init(literalCapacity: N, interpolationCount: M) — Self is
        // the accumulator, pinned by the final `init(interpolation:)`.
        let dsi_local = self.define_local("$dsi", true, span.clone());
        let lit_cap = self.alloc_expr(HirExpr::Literal {
            value: HirLiteral::Integer(literal_capacity as i128),
            span: span.clone(),
        });
        let interp_count = self.alloc_expr(HirExpr::Literal {
            value: HirLiteral::Integer(interpolation_count as i128),
            span: span.clone(),
        });
        let init_call = self.alloc_expr(HirExpr::ImplicitMember {
            owner: None,
            name: self.member_name(acc_init),
            args: Some(self.requirement_args(acc_init, vec![lit_cap, interp_count])),
            requirement: Some(acc_init),
            span: span.clone(),
        });
        stmts.push(self.alloc_stmt(HirStmt::Let {
            local: dsi_local,
            ty: None,
            value: Some(init_call),
            span: span.clone(),
        }));

        // For each part, emit appendLiteral or appendInterpolation
        for part in parts {
            let dsi_ref = self.alloc_expr(HirExpr::Local(dsi_local, span.clone()));
            match part {
                StringPart::Literal(text) => {
                    if text.is_empty() {
                        continue;
                    }
                    let str_lit = self.alloc_expr(HirExpr::Literal {
                        value: HirLiteral::String {
                            value: text.clone(),
                            escape_errors: Vec::new(),
                        },
                        span: span.clone(),
                    });
                    let append = self.alloc_expr(HirExpr::ProtocolCall {
                        requirement: Some(append_literal),
                        from_operator: false,
                        receiver: dsi_ref,
                        protocol: interpolatable,
                        method: self.member_name(append_literal),
                        type_args: None,
                        args: self.requirement_args(append_literal, vec![str_lit]),
                        span: span.clone(),
                    });
                    stmts.push(self.alloc_stmt(HirStmt::Expr {
                        expr: append,
                        span: span.clone(),
                    }));
                },
                StringPart::Hole { expr, format } => {
                    // A hole that failed to parse lowers to `HirExpr::Error`;
                    // the parser already reported it ("invalid expression in
                    // string interpolation: …", #200), so the build stops
                    // before the `Error` type could reach monomorphization.
                    let lowered = self.lower_expr_src(expr);

                    let mut args = vec![HirCallArg {
                        trailing_closure: false,
                        label: None,
                        value: lowered,
                    }];

                    // If format spec is present, parse it and build FormatOptions
                    if let Some(spec_str) = format
                        && let Some(opts_expr) = self.build_format_options_from_spec(spec_str, span)
                    {
                        args.push(HirCallArg {
                            trailing_closure: false,
                            label: None,
                            value: opts_expr,
                        });
                    }

                    // Not a lang item: `appendInterpolation` is the
                    // language-defined hook name each accumulator overloads
                    // itself (see `Interpolatable`), resolved like any
                    // user-written method call — as `+` is for operators.
                    let append = self.alloc_expr(HirExpr::MethodCall {
                        receiver: dsi_ref,
                        method: HirName::name(INTERPOLATION_HOOK),
                        type_args: None,
                        args,
                        span: span.clone(),
                    });
                    stmts.push(self.alloc_stmt(HirStmt::Expr {
                        expr: append,
                        span: span.clone(),
                    }));
                },
            }
        }

        // Tail expression: .init(interpolation: $dsi), Self = the literal's
        // type. Its parameter is `Self.Interpolation`, which is what ties the
        // accumulator's type to the result's.
        let dsi_ref = self.alloc_expr(HirExpr::Local(dsi_local, span.clone()));
        let build_call = self.alloc_expr(HirExpr::ImplicitMember {
            owner: None,
            name: self.member_name(finish),
            args: Some(self.requirement_args(finish, vec![dsi_ref])),
            requirement: Some(finish),
            span: span.clone(),
        });

        let block = self.alloc_expr(HirExpr::Block {
            body: HirBlock {
                stmts,
                tail_expr: Some(build_call),
            },
            span: span.clone(),
            own_scope: false,
        });

        self.alloc_expr(HirExpr::Sugar {
            kind: SugarKind::StringInterpolation,
            inner: block,
            span: span.clone(),
        })
    }

    /// A spec's width or precision: an integer literal, or the value a
    /// nested hole names, lowered as that path would be in an expression.
    fn format_count(&mut self, count: &crate::format_spec::Count, span: &Span) -> HirExprId {
        use crate::format_spec::Count;
        match count {
            Count::Literal(n) => self.alloc_expr(HirExpr::Literal {
                value: HirLiteral::Integer(*n as i128),
                span: span.clone(),
            }),
            Count::Name(path) => {
                let segments: Vec<crate::syntax::PathSeg> = path
                    .split('.')
                    .map(|name| crate::syntax::PathSeg {
                        name: name.to_string(),
                        type_args: None,
                        span: span.clone(),
                    })
                    .collect();
                self.lower_path(&segments, span)
            },
        }
    }

    /// Build a FormatOptions expression from a format spec string: a call to
    /// the tagged `_formatSpecOptions` with every setting the spec spells (the
    /// enum settings as their codes), so no field or case is named here.
    /// Returns None if the spec can't be parsed or the lang item is missing.
    fn build_format_options_from_spec(&mut self, spec: &str, span: &Span) -> Option<HirExprId> {
        use crate::format_spec::{self, Alignment, FormatType, SignMode};

        let parsed = match format_spec::parse_format_spec(spec) {
            Ok(s) => s,
            Err(e) => {
                self.ctx.accumulate(
                    Diagnostic::error()
                        .with_code("E708")
                        .with_message(format!("invalid format specifier: {e}"))
                        .with_labels(vec![Label::primary(span.file_id, span.range())]),
                );
                return None;
            },
        };

        let builder =
            self.require_builtin(Builtin::FormatSpecOptions, "a format specifier", span)?;
        let int = |this: &mut Self, n: i64| {
            this.alloc_expr(HirExpr::Literal {
                value: HirLiteral::Integer(n as i128),
                span: span.clone(),
            })
        };
        let bool = |this: &mut Self, b: bool| {
            this.alloc_expr(HirExpr::Literal {
                value: HirLiteral::Bool(b),
                span: span.clone(),
            })
        };
        // `width` / `precision`: a flag and the count (an unused count is 0).
        // A nested hole (`{w}`) reads the named value at runtime.
        let count = |this: &mut Self, count: &Option<crate::format_spec::Count>| {
            let has = bool(this, count.is_some());
            let value = match count {
                Some(count) => this.format_count(count, span),
                None => int(this, 0),
            };
            (has, value)
        };
        let (has_width, width) = count(self, &parsed.width);
        let (has_precision, precision) = count(self, &parsed.precision);
        let alignment = int(
            self,
            match parsed.alignment {
                Alignment::Left => 0,
                Alignment::Right => 1,
                Alignment::Center => 2,
            },
        );
        // Synthesized from a parsed format spec, not source text — there is
        // no escape to fail.
        let fill = self.alloc_expr(HirExpr::Literal {
            value: HirLiteral::Char {
                value: parsed.fill as u32,
                escape_errors: Vec::new(),
            },
            span: span.clone(),
        });
        let radix = int(
            self,
            match parsed.format_type {
                FormatType::Binary => 2,
                FormatType::Octal => 8,
                FormatType::Hex | FormatType::HexUpper => 16,
                _ => 10,
            },
        );
        let uppercase = bool(self, matches!(parsed.format_type, FormatType::HexUpper));
        let sign = int(
            self,
            match parsed.sign {
                SignMode::Negative => 0,
                SignMode::Always => 1,
                SignMode::Space => 2,
            },
        );
        let alternate = bool(self, parsed.alternate);
        let float_style = int(
            self,
            match parsed.format_type {
                FormatType::Fixed => 1,
                FormatType::Scientific => 2,
                FormatType::ScientificUpper => 3,
                FormatType::Percent => 4,
                _ => 0,
            },
        );
        let debug = bool(self, matches!(parsed.format_type, FormatType::Debug));

        let args = [
            has_width,
            width,
            has_precision,
            precision,
            alignment,
            fill,
            radix,
            uppercase,
            sign,
            alternate,
            float_style,
            debug,
        ]
        .into_iter()
        .map(|value| HirCallArg {
            trailing_closure: false,
            label: None,
            value,
        })
        .collect();
        let callee = self.alloc_expr(HirExpr::Def(builder, Vec::new(), span.clone()));
        Some(self.alloc_expr(HirExpr::Call {
            callee,
            args,
            span: span.clone(),
        }))
    }

    // ===== Builtin resolution helper =====

    /// Resolve a builtin type/protocol to its entity ID.
    /// Uses ResolveBuiltin query (cached, resolves from root context).
    /// `receiver.<op>(args)` as a call to the operator's tagged requirement,
    /// spelled and labelled as that requirement declares itself. A protocol
    /// without the method tag is E159 — never a by-name lookup.
    fn operator_call(
        &mut self,
        op_req: OperatorRequirement,
        protocol: kestrel_hecs::Entity,
        receiver: HirExprId,
        args: Vec<HirExprId>,
        span: &Span,
    ) -> HirExprId {
        let Some(requirement) = self.protocol_requirement(protocol, op_req.method) else {
            self.require_builtin(op_req.method, "this operator", span);
            return self.alloc_expr(HirExpr::Error { span: span.clone() });
        };
        let args = self.requirement_args(requirement, args);
        self.alloc_expr(HirExpr::ProtocolCall {
            requirement: Some(requirement),
            from_operator: true,
            receiver,
            protocol,
            method: self.member_name(requirement),
            type_args: None,
            args,
            span: span.clone(),
        })
    }

    /// The `@builtin`-tagged requirement `method` of `protocol` — what a
    /// desugaring's `ProtocolCall` names as its `requirement`, so inference
    /// and MIR dispatch through THAT requirement, never a by-name member
    /// lookup. `None` when the tag is missing or sits on another protocol.
    pub(crate) fn protocol_requirement(
        &self,
        protocol: kestrel_hecs::Entity,
        method: Builtin,
    ) -> Option<kestrel_hecs::Entity> {
        self.resolve_builtin(method)
            .filter(|&m| self.ctx.parent_of(m) == Some(protocol))
    }

    pub(crate) fn resolve_builtin(&self, builtin: Builtin) -> Option<kestrel_hecs::Entity> {
        let result = self.ctx.query(ResolveBuiltin {
            builtin,
            root: self.root,
        });
        if result.is_none() {
            kestrel_debug::ktrace!("hir-lower", "builtin not found: {:?}", builtin);
        }
        result
    }

    /// The `@builtin`-tagged lang item a desugaring of `what` needs, or E159
    /// at `span` when no declaration carries the tag. Never a by-name guess.
    pub(crate) fn require_builtin(
        &self,
        builtin: Builtin,
        what: &str,
        span: &Span,
    ) -> Option<kestrel_hecs::Entity> {
        let entity = self.resolve_builtin(builtin);
        if entity.is_none() {
            self.ctx.accumulate(
                Diagnostic::error()
                    .with_code("E159")
                    .with_message(format!(
                        "{what} requires the `{}` lang item",
                        builtin.name()
                    ))
                    .with_labels(vec![Label::primary(span.file_id, span.range())])
                    .with_notes(vec!["is the standard library imported?".to_string()]),
            );
        }
        entity
    }

    /// A desugaring that could not be built (its diagnostic already
    /// emitted): `kind`-tagged sugar around an error, so inference absorbs it.
    pub(crate) fn error_sugar(&mut self, kind: SugarKind, span: &Span) -> HirExprId {
        let inner = self.alloc_expr(HirExpr::Error { span: span.clone() });
        self.alloc_expr(HirExpr::Sugar {
            kind,
            inner,
            span: span.clone(),
        })
    }

    /// The name a desugaring's call to `member` carries: the member's own
    /// declared name (`init` for an initializer), read off the tagged entity
    /// so no desugaring spells a stdlib name.
    /// Positional call args labelled from `requirement`'s own parameter
    /// labels, so compiler-built calls never spell a lang item's labels.
    fn requirement_args(
        &self,
        requirement: kestrel_hecs::Entity,
        values: Vec<HirExprId>,
    ) -> Vec<HirCallArg> {
        let labels: Vec<Option<String>> = self
            .ctx
            .get::<kestrel_ast_builder::Callable>(requirement)
            .map(|c| c.params.iter().map(|p| p.label.clone()).collect())
            .unwrap_or_default();
        values
            .into_iter()
            .enumerate()
            .map(|(i, value)| HirCallArg {
                trailing_closure: false,
                label: labels.get(i).cloned().flatten(),
                value,
            })
            .collect()
    }

    pub(crate) fn member_name(&self, member: kestrel_hecs::Entity) -> HirName {
        kestrel_name_res::helpers::member_lookup_name(self.ctx, member)
            .map_or(HirName::Missing, HirName::name)
    }

    /// The lang-item enum case `case` as a pattern, matched by the case
    /// entity itself (`HirPat::Variant`). A wildcard after E159 when the tag
    /// is missing.
    pub(crate) fn lang_case_pat(
        &mut self,
        case: Builtin,
        args: Vec<HirPatArg>,
        what: &str,
        span: &Span,
    ) -> HirPatId {
        match self.require_builtin(case, what, span) {
            Some(entity) => self.alloc_pat(HirPat::Variant {
                entity,
                args,
                span: span.clone(),
            }),
            None => self.alloc_pat(HirPat::Wildcard { span: span.clone() }),
        }
    }

    /// `.case(arg)` / `.case` for the lang-item enum case `case`: an implicit
    /// member pinned to the case entity (`requirement`), so inference takes
    /// that case — never whatever a lookup of its spelling would find. An
    /// error expression after E159 when the tag is missing.
    pub(crate) fn lang_case_value(
        &mut self,
        case: Builtin,
        arg: Option<HirExprId>,
        what: &str,
        span: &Span,
    ) -> HirExprId {
        let Some(entity) = self.require_builtin(case, what, span) else {
            return self.alloc_expr(HirExpr::Error { span: span.clone() });
        };
        self.alloc_expr(HirExpr::ImplicitMember {
            owner: None,
            name: self.member_name(entity),
            args: arg.map(|value| {
                vec![HirCallArg {
                    trailing_closure: false,
                    label: None,
                    value,
                }]
            }),
            requirement: Some(entity),
            span: span.clone(),
        })
    }

    /// Emit a diagnostic for a binary operator whose protocol couldn't be resolved.
    fn emit_missing_operator_diagnostic(&self, op: &BinaryOp, span: &Span) {
        self.ctx.accumulate(
            Diagnostic::error()
                .with_code("E125")
                .with_message(format!(
                    "unsupported binary operator '{}'",
                    binary_op_symbol(op)
                ))
                .with_labels(vec![Label::primary(span.file_id, span.range())])
                .with_notes(vec!["is the standard library imported?".to_string()]),
        );
    }
}

// ===== Operator table lookups =====

use kestrel_hir::body::{
    OperatorRequirement, lookup_binary_op, lookup_compound_assign_op, lookup_postfix_op,
    lookup_short_circuit_op, lookup_unary_op,
};

/// Human-readable symbol for a binary operator.
fn binary_op_symbol(op: &BinaryOp) -> &'static str {
    op.symbol()
}

/// Human-readable symbol for a unary operator.
fn unary_op_symbol(op: &UnaryOp) -> &'static str {
    op.symbol()
}

fn postfix_op_symbol(op: &PostfixOp) -> &'static str {
    op.symbol()
}

/// Human-readable symbol for a compound assignment operator.
fn compound_assign_op_symbol(op: &CompoundAssignOp) -> &'static str {
    match op {
        CompoundAssignOp::AddAssign => "+=",
        CompoundAssignOp::SubAssign => "-=",
        CompoundAssignOp::MulAssign => "*=",
        CompoundAssignOp::DivAssign => "/=",
        CompoundAssignOp::RemAssign => "%=",
        CompoundAssignOp::BitAndAssign => "&=",
        CompoundAssignOp::BitOrAssign => "|=",
        CompoundAssignOp::BitXorAssign => "^=",
        CompoundAssignOp::ShlAssign => "<<=",
        CompoundAssignOp::ShrAssign => ">>=",
    }
}

/// The pieces of an `ExprInterpolatedString`. The lexer split the literal
/// into `StringFragment` tokens and `StringInterpolation` nodes, and the
/// parser parsed every hole in place, so nothing is re-lexed here: fragments
/// are decoded with the shared escape table and each hole is a node of its
/// own, with real file spans (#166 by construction).
///
/// Multi-line literals need indentation stripped across lines that may
/// contain holes, so the body is assembled with one placeholder character per
/// hole, processed as text, and split back at the placeholders.
fn interpolated_string_parts(node: &SyntaxNode, span: &Span, file_id: usize) -> Vec<StringPart> {
    use kestrel_ast::escape::{Escaped, decode_escape};

    let multiline = token(node, SyntaxKind::StringStart).is_some_and(|t| t.text() == "\"\"\"");
    let holes: Vec<SyntaxNode> = node
        .children()
        .filter(|c| c.kind() == SyntaxKind::StringInterpolation)
        .collect();

    // The body with each hole replaced by a placeholder no fragment uses.
    let fragments: String = node
        .children_with_tokens()
        .filter_map(SyntaxElement::into_token)
        .filter(|t| t.kind() == SyntaxKind::StringFragment)
        .map(|t| t.text().to_string())
        .collect();
    let placeholder = (0xE000u32..)
        .filter_map(char::from_u32)
        .find(|c| !fragments.contains(*c))
        .expect("a free private-use character");
    let mut body = String::new();
    for element in node.children_with_tokens() {
        match element {
            SyntaxElement::Token(t) if t.kind() == SyntaxKind::StringFragment => {
                body.push_str(t.text())
            },
            SyntaxElement::Node(n) if n.kind() == SyntaxKind::StringInterpolation => {
                body.push(placeholder)
            },
            _ => {},
        }
    }
    // Indent errors are reported for plain multi-line literals (see
    // `literal::decode_string_literal_token`); an interpolated one strips
    // best-effort.
    if multiline {
        body = crate::string_token::process_multiline_body(&body, 0, 0).value;
    }

    let mut parts = Vec::new();
    let mut holes = holes.into_iter();
    let mut literal = String::new();
    let mut chars = body.char_indices().peekable();
    while let Some((_, c)) = chars.next() {
        if c == placeholder {
            if !literal.is_empty() {
                parts.push(StringPart::Literal(std::mem::take(&mut literal)));
            }
            if let Some(hole) = holes.next() {
                parts.push(interpolation_hole(&hole, span, file_id));
            }
            continue;
        }
        if c != '\\' {
            literal.push(c);
            continue;
        }
        // The literal segments go through the SAME escape table as a plain
        // string (`kestrel_ast::escape`, F26).
        let decoded = decode_escape(&mut chars);
        match decoded.result {
            Ok(Escaped::Scalar(cp)) => match char::from_u32(cp) {
                Some(ch) => literal.push(ch),
                None => literal.push_str(&decoded.raw),
            },
            Ok(Escaped::LineContinuation) => {},
            // `\(` never reaches here — the lexer turned every hole into a
            // node. Malformed escapes keep their source text; reporting them
            // is the plain-literal path's job.
            Ok(Escaped::Interpolation) | Err(_) => literal.push_str(&decoded.raw),
        }
    }
    if !literal.is_empty() {
        parts.push(StringPart::Literal(literal));
    }
    parts
}

/// One `\( expr (: spec)? )` hole. A hole the parser could not parse holds
/// an `Error` node (its error is already reported) and lowers to an error
/// expression spanning the hole.
fn interpolation_hole(hole: &SyntaxNode, string_span: &Span, file_id: usize) -> StringPart {
    let expr = match expr_children(hole).next() {
        Some(e) => ExprSrc::Node(e),
        None if hole.text_range().is_empty() => ExprSrc::Error(string_span.clone()),
        None => ExprSrc::Error(kestrel_syntax_tree::utils::get_node_span(hole, file_id)),
    };
    let format = hole
        .children()
        .find(|c| c.kind() == SyntaxKind::FormatSpecifier)
        .map(|f| {
            f.children_with_tokens()
                .filter_map(SyntaxElement::into_token)
                .filter(|t| t.kind() == SyntaxKind::FormatSpec)
                .map(|t| t.text().to_string())
                .collect::<String>()
        });
    StringPart::Hole { expr, format }
}
