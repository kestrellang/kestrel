//! # Decision Tree Compilation (Maranget 2008)
//!
//! Compiles pattern matrices into decision trees — an IR between patterns
//! and control flow that codegen (execution graph lowering) can consume.
//!
//! Uses the shared `PatternMatrix::specialize` and `FlatPat::decompose`,
//! so there is no duplicated specialization logic.
//!
//! ## Tree Structure
//!
//! ```text
//! match x {
//!     .None => 0
//!     .Some(0) => 1
//!     .Some(n) => n
//! }
//! ```
//!
//! Compiles to:
//!
//! ```text
//! Switch(x, [
//!     None => Success(arm 0),
//!     Some => Switch(x.Some.0, [
//!         0 => Success(arm 1),
//!         _ => Success(arm 2, [n = x.Some.0])
//!     ])
//! ])
//! ```
//!
//! ## Variants
//!
//! - `Switch` — test a value, branch by constructor
//! - `Success` — matched an arm, extract bindings
//! - `Guard` — test a guard condition, branch on pass/fail
//! - `Failure` — unreachable if exhaustiveness passed
//!
//! ## Column Selection
//!
//! Uses the "necessity" heuristic: prefer the column with the most distinct
//! constructors, minimizing the total number of tests.

use kestrel_ast_builder::Name;
use kestrel_hecs::{Entity, QueryContext};
use kestrel_hir::body::*;
use kestrel_hir::res::LocalId;
use kestrel_type_infer::result::ResolvedTy;

use super::constructor::Constructor;
use super::flat_pat::FlatPat;
use super::matrix::{PatternMatrix, PatternRow};

// ===== Output types =====

/// A path from the scrutinee to a sub-value.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum PathElement {
    /// Struct field access
    Field(String),
    /// Tuple/array index
    Index(usize),
    /// Enum variant downcast
    Downcast(String),
    /// Array pattern suffix element accessed from the end.
    /// `offset` is 1-based: 1 = last, 2 = second-to-last, etc.
    /// MIR lowers as `matchGet(matchLength() - offset)`.
    IndexFromEnd(usize),
    /// The payload of an existential box, viewed as the given type (an
    /// `is T` pattern proved it is one). Borrowed in place, never moved.
    Payload(ResolvedTy),
    /// Rest slice of an array pattern (the `..name` binding).
    /// MIR lowers as `matchSlice(prefix_len, matchLength() - suffix_len)`.
    RestSlice {
        prefix_len: usize,
        suffix_len: usize,
    },
}

/// Path from the scrutinee root to a sub-value.
pub type AccessPath = Vec<PathElement>;

/// A binding extracted from a pattern.
#[derive(Debug, Clone)]
pub struct Binding {
    pub local_id: LocalId,
    pub name: String,
    pub is_mutable: bool,
    /// `&`/`&mutating` binder (stage 1.5 `&` patterns): the binding takes
    /// the projected place IN PLACE instead of copying out.
    pub by_ref: Option<bool>,
    pub ty: ResolvedTy,
    pub path: AccessPath,
}

/// The decision tree for pattern matching.
#[derive(Debug, Clone)]
pub enum DecisionTree {
    /// Test a value and branch by constructor.
    Switch {
        path: AccessPath,
        ty: ResolvedTy,
        cases: Vec<(Constructor, DecisionTree)>,
        default: Option<Box<DecisionTree>>,
    },
    /// Successfully matched an arm.
    Success {
        arm_index: usize,
        bindings: Vec<Binding>,
    },
    /// Guard check: test condition, branch on result.
    Guard {
        arm_index: usize,
        bindings: Vec<Binding>,
        success: Box<DecisionTree>,
        failure: Box<DecisionTree>,
    },
    /// No match — unreachable if exhaustiveness passed.
    Failure,
}

// ===== Compilation =====

/// Compile patterns into a decision tree.
///
/// Uses the shared `PatternMatrix::specialize` for all specialization —
/// no duplicated pattern decomposition.
pub fn compile(
    hir: &HirBody,
    query: &QueryContext<'_>,
    root: Entity,
    patterns: &[FlatPat],
    arm_pat_ids: &[HirPatId],
    scrutinee_ty: &ResolvedTy,
    has_guards: &[bool],
) -> DecisionTree {
    // Build initial matrix
    let mut matrix = PatternMatrix::single_column(scrutinee_ty.clone());
    for (i, pat) in patterns.iter().enumerate() {
        let guard = has_guards.get(i).copied().unwrap_or(false);
        matrix.push(PatternRow::new(vec![pat.clone()], i, guard));
    }

    let col_paths = vec![vec![]]; // single column = scrutinee root
    compile_matrix(
        hir,
        query,
        root,
        &matrix,
        &col_paths,
        arm_pat_ids,
        scrutinee_ty,
    )
}

/// Recursive matrix compilation.
fn compile_matrix(
    hir: &HirBody,
    query: &QueryContext<'_>,
    root: Entity,
    matrix: &PatternMatrix,
    col_paths: &[AccessPath],
    arm_pat_ids: &[HirPatId],
    scrutinee_ty: &ResolvedTy,
) -> DecisionTree {
    // Base: empty matrix = no patterns match
    if matrix.is_empty() {
        return DecisionTree::Failure;
    }

    // Base: zero-width matrix, or a first row that matches anything in every
    // remaining column = first row wins. Splitting further would only copy
    // that row into every branch: a match of n boolean columns whose first
    // row is all wildcards otherwise builds 2^n - 1 switches (H25). A guard
    // on that row falls through to the remaining rows inside the leaf.
    if matrix.is_unit() {
        return compile_leaf(hir, query, root, &matrix.rows, arm_pat_ids, scrutinee_ty);
    }
    if let Some(first) = matrix
        .rows
        .first()
        .filter(|row| row.pats.iter().all(|p| p.is_wildcard_like()))
    {
        if !first.has_guard {
            return compile_leaf(
                hir,
                query,
                root,
                &matrix.rows[..1],
                arm_pat_ids,
                scrutinee_ty,
            );
        }
        // The guard can fail, and the rows below still have columns to test:
        // compile them as a matrix, not as leaves that would match blindly
        // (#347).
        let rest = PatternMatrix {
            rows: matrix.rows[1..]
                .iter()
                .filter(|r| r.arm_index != first.arm_index)
                .cloned()
                .collect(),
            col_types: matrix.col_types.clone(),
        };
        let failure = compile_matrix(
            hir,
            query,
            root,
            &rest,
            col_paths,
            arm_pat_ids,
            scrutinee_ty,
        );
        let mut tree = compile_leaf(
            hir,
            query,
            root,
            &matrix.rows[..1],
            arm_pat_ids,
            scrutinee_ty,
        );
        if let DecisionTree::Guard { failure: slot, .. } = &mut tree {
            **slot = failure;
        }
        return tree;
    }

    // Select best column (most distinct constructors)
    let col = select_column(matrix);
    let col_type = &matrix.col_types[col];
    let col_path = &col_paths[col];

    // Collect constructors in this column
    let head_ctors = matrix.head_constructors(col);

    // Check completeness
    let all_ctors = Constructor::all_for_type(query, root, col_type);
    let is_complete = all_ctors.as_ref().is_some_and(|all| {
        head_ctors.len() >= all.len() && all.iter().all(|c| head_ctors.contains(c))
    });

    // Build cases
    let mut cases = Vec::new();
    for ctor in &head_ctors {
        let specialized = matrix.specialize(query, root, col, ctor);
        let new_paths = build_specialized_paths(col_paths, col, ctor, query);
        let subtree = compile_matrix(
            hir,
            query,
            root,
            &specialized,
            &new_paths,
            arm_pat_ids,
            scrutinee_ty,
        );
        cases.push((ctor.clone(), subtree));
    }

    // Default case for incomplete constructor sets
    let default = if !is_complete {
        let default_matrix = matrix.default_matrix(col);
        let default_paths = build_default_paths(col_paths, col);
        if !default_matrix.is_empty() {
            Some(Box::new(compile_matrix(
                hir,
                query,
                root,
                &default_matrix,
                &default_paths,
                arm_pat_ids,
                scrutinee_ty,
            )))
        } else {
            Some(Box::new(DecisionTree::Failure))
        }
    } else {
        None
    };

    DecisionTree::Switch {
        path: col_path.clone(),
        ty: col_type.clone(),
        cases,
        default,
    }
}

/// Compile a leaf node (matrix width is 0).
fn compile_leaf(
    hir: &HirBody,
    query: &QueryContext<'_>,
    root: Entity,
    rows: &[PatternRow],
    arm_pat_ids: &[HirPatId],
    scrutinee_ty: &ResolvedTy,
) -> DecisionTree {
    let Some(row) = rows.first() else {
        return DecisionTree::Failure;
    };

    // Collect bindings from the ORIGINAL HirPat (not the flattened one).
    // `row.matched` is the constructor trail this leaf was reached through, so
    // an or-pattern picks the alternative that actually matched (#187).
    let bindings = arm_pat_ids
        .get(row.arm_index)
        .map(|&pat_id| {
            let mut bindings = Vec::new();
            let cx = BindCx {
                hir,
                query,
                root,
                matched: &row.matched,
            };
            collect_bindings(&cx, pat_id, scrutinee_ty, &vec![], &mut bindings);
            bindings
        })
        .unwrap_or_default();

    if row.has_guard {
        let remaining: Vec<_> = rows
            .iter()
            .skip(1)
            .filter(|r| r.arm_index != row.arm_index)
            .cloned()
            .collect();
        let failure = if remaining.is_empty() {
            DecisionTree::Failure
        } else {
            compile_leaf(hir, query, root, &remaining, arm_pat_ids, scrutinee_ty)
        };

        DecisionTree::Guard {
            arm_index: row.arm_index,
            bindings,
            success: Box::new(DecisionTree::Success {
                arm_index: row.arm_index,
                bindings: vec![],
            }),
            failure: Box::new(failure),
        }
    } else {
        DecisionTree::Success {
            arm_index: row.arm_index,
            bindings,
        }
    }
}

/// Select the best column to split on (necessity heuristic).
fn select_column(matrix: &PatternMatrix) -> usize {
    if matrix.width() <= 1 {
        return 0;
    }

    let mut best_col = 0;
    let mut best_score = 0usize;

    for col in 0..matrix.width() {
        let score = matrix.head_constructors(col).len();
        if score > best_score {
            best_score = score;
            best_col = col;
        }
    }

    best_col
}

/// Build access paths for a specialized matrix.
fn build_specialized_paths(
    col_paths: &[AccessPath],
    col: usize,
    ctor: &Constructor,
    query: &QueryContext<'_>,
) -> Vec<AccessPath> {
    let col_path = &col_paths[col];
    let arity = ctor.arity();

    let mut new_paths = Vec::with_capacity(col_paths.len() - 1 + arity);

    // Paths before the column
    new_paths.extend_from_slice(&col_paths[..col]);

    // Paths for the constructor's fields
    for i in 0..arity {
        let mut field_path = col_path.clone();
        match ctor {
            Constructor::Variant { entity, .. } => {
                // Use the raw entity name, not display_name which adds "(_)" for payloads
                let name = query
                    .get::<Name>(*entity)
                    .map(|n| n.0.clone())
                    .unwrap_or_else(|| format!("{:?}", entity));
                field_path.push(PathElement::Downcast(name));
                field_path.push(PathElement::Index(i));
            },
            // An open array case is `prefix, rest, suffix`: suffix slots sit
            // at a runtime offset from the end, not at a fixed index.
            Constructor::Array {
                prefix_len,
                suffix_len,
                has_rest: true,
            } => {
                field_path.push(match i.cmp(prefix_len) {
                    std::cmp::Ordering::Less => PathElement::Index(i),
                    std::cmp::Ordering::Equal => PathElement::RestSlice {
                        prefix_len: *prefix_len,
                        suffix_len: *suffix_len,
                    },
                    std::cmp::Ordering::Greater => {
                        PathElement::IndexFromEnd(suffix_len - (i - prefix_len - 1))
                    },
                });
            },
            Constructor::Tuple { .. } | Constructor::Array { .. } => {
                field_path.push(PathElement::Index(i));
            },
            // Struct children are in declaration order (`flatten` expands to
            // every field); address each by name, not as a tuple element.
            Constructor::Struct { entity, .. } => {
                let field = crate::constructor::collect_fields(query, *entity)
                    .get(i)
                    .and_then(|&f| query.get::<Name>(f).map(|n| n.0.clone()))
                    .unwrap_or_default();
                field_path.push(PathElement::Field(field));
            },
            Constructor::TypeTest(target) => {
                field_path.push(PathElement::Payload(target.clone()));
            },
            _ => {}, // Literals have no sub-fields
        }
        new_paths.push(field_path);
    }

    // Paths after the column
    if col + 1 < col_paths.len() {
        new_paths.extend_from_slice(&col_paths[col + 1..]);
    }

    new_paths
}

/// Build access paths for a default matrix (remove one column).
fn build_default_paths(col_paths: &[AccessPath], col: usize) -> Vec<AccessPath> {
    let mut paths = Vec::with_capacity(col_paths.len() - 1);
    paths.extend_from_slice(&col_paths[..col]);
    if col + 1 < col_paths.len() {
        paths.extend_from_slice(&col_paths[col + 1..]);
    }
    paths
}

// ===== Binding collection =====

/// Recursively collect bindings from a HirPat.
/// Fixed inputs to `collect_bindings`.
struct BindCx<'a, 'q> {
    hir: &'a HirBody,
    query: &'a QueryContext<'q>,
    root: Entity,
    /// The constructor trail the leaf was reached through.
    matched: &'a [Constructor],
}

/// Collect `pat_id`'s bindings. `ty` is the type of the value `pat_id`
/// matches; tuple suffix indices depend on its arity.
fn collect_bindings(
    cx: &BindCx<'_, '_>,
    pat_id: HirPatId,
    ty: &ResolvedTy,
    path: &AccessPath,
    bindings: &mut Vec<Binding>,
) {
    let (hir, query) = (cx.hir, cx.query);
    match &hir.pats[pat_id] {
        HirPat::Binding { local, by_ref, .. } => {
            let local_data = &hir.locals[*local];
            bindings.push(Binding {
                local_id: *local,
                name: local_data.name.clone(),
                is_mutable: local_data.is_mut,
                by_ref: *by_ref,
                ty: ResolvedTy::Error, // resolved later by codegen
                path: path.clone(),
            });
        },

        HirPat::At {
            binding,
            subpattern,
            ..
        } => {
            let local_data = &hir.locals[*binding];
            bindings.push(Binding {
                local_id: *binding,
                name: local_data.name.clone(),
                is_mutable: local_data.is_mut,
                by_ref: None,
                ty: ResolvedTy::Error,
                path: path.clone(),
            });
            collect_bindings(cx, *subpattern, ty, path, bindings);
        },

        HirPat::Tuple { prefix, suffix, .. } => {
            let elem_tys = match ty {
                ResolvedTy::Tuple(tys) => tys.as_slice(),
                _ => &[],
            };
            // Suffix elements sit at the END of the tuple: with a `..` the
            // arity exceeds `prefix + suffix` (flattening agrees).
            let arity = elem_tys.len().max(prefix.len() + suffix.len());
            let suffix_start = arity - suffix.len();
            let positioned = prefix.iter().enumerate().chain(
                suffix
                    .iter()
                    .enumerate()
                    .map(|(j, e)| (suffix_start + j, e)),
            );
            for (i, &elem) in positioned {
                let mut elem_path = path.clone();
                elem_path.push(PathElement::Index(i));
                let elem_ty = elem_tys.get(i).unwrap_or(&ResolvedTy::Error);
                collect_bindings(cx, elem, elem_ty, &elem_path, bindings);
            }
        },

        HirPat::Variant { args, .. } | HirPat::ImplicitVariant { args, .. } => {
            let case_name = match &hir.pats[pat_id] {
                HirPat::ImplicitVariant { name, .. } => name.as_str_or_empty().to_string(),
                HirPat::Variant { entity, .. } => query
                    .get::<Name>(*entity)
                    .map(|n| n.0.clone())
                    .unwrap_or_else(|| format!("{:?}", entity)),
                _ => unreachable!(),
            };
            let field_tys =
                crate::flat_pat::variant_pattern_field_types(query, cx.root, &hir.pats[pat_id], ty);
            for (i, arg) in args.iter().enumerate() {
                let mut arg_path = path.clone();
                arg_path.push(PathElement::Downcast(case_name.clone()));
                arg_path.push(PathElement::Index(i));
                let arg_ty = field_tys.get(i).unwrap_or(&ResolvedTy::Error);
                collect_bindings(cx, arg.pattern, arg_ty, &arg_path, bindings);
            }
        },

        HirPat::Array {
            prefix,
            rest,
            suffix,
            ..
        } => {
            let elem_ty = crate::constructor::array_element_ty(query, cx.root, ty);
            // Prefix: indexed from the start.
            for (i, &elem) in prefix.iter().enumerate() {
                let mut elem_path = path.clone();
                elem_path.push(PathElement::Index(i));
                collect_bindings(cx, elem, &elem_ty, &elem_path, bindings);
            }
            // Suffix: when a rest is present, suffix elements are positioned
            // from the end (runtime `len - offset`); without a rest the
            // total length is fixed and we can use absolute indices.
            let suffix_len = suffix.len();
            for (j, &elem) in suffix.iter().enumerate() {
                let mut elem_path = path.clone();
                if rest.is_some() {
                    // offset_from_end = suffix_len - j (1-based: last element = 1)
                    elem_path.push(PathElement::IndexFromEnd(suffix_len - j));
                } else {
                    elem_path.push(PathElement::Index(prefix.len() + j));
                }
                collect_bindings(cx, elem, &elem_ty, &elem_path, bindings);
            }
            // Named rest binding → Slice[T] extracted via matchSlice.
            if let Some(Some(local)) = rest {
                let local_data = &hir.locals[*local];
                let mut rest_path = path.clone();
                rest_path.push(PathElement::RestSlice {
                    prefix_len: prefix.len(),
                    suffix_len,
                });
                bindings.push(Binding {
                    local_id: *local,
                    name: local_data.name.clone(),
                    is_mutable: local_data.is_mut,
                    by_ref: None,
                    ty: ResolvedTy::Error,
                    path: rest_path,
                });
            }
        },

        HirPat::Struct { entity, fields, .. } => {
            for field in fields {
                if let Some(pat) = field.pattern {
                    let name = field.field_name.as_str_or_empty();
                    let field_ty =
                        crate::flat_pat::struct_field_type(query, cx.root, *entity, name, ty);
                    let mut field_path = path.clone();
                    field_path.push(PathElement::Field(name.to_string()));
                    collect_bindings(cx, pat, &field_ty, &field_path, bindings);
                }
            }
        },

        HirPat::Or { alternatives, .. } => {
            // The matrix expands an or-pattern into one row per alternative, so
            // each alternative reaches its OWN leaf. Collect bindings from the
            // alternative this leaf matched — identified by the constructor trail
            // `matched` — because the binding's access path (which downcast /
            // field index) is the matched alternative's. Using the first
            // alternative unconditionally extracts via the wrong path on the
            // others (#187). The type checker guarantees every alternative binds
            // the same names, so falling back to the first when no head matches
            // (e.g. literal alternatives, which bind nothing) is sound.
            let chosen = alternatives
                .iter()
                .copied()
                .find(|&alt| or_alternative_matches(hir, query, alt, cx.matched))
                .or_else(|| alternatives.first().copied());
            if let Some(alt) = chosen {
                collect_bindings(cx, alt, ty, path, bindings);
            }
        },

        // `c is T { .. }`: `c` borrows the payload; `sub` reads into it.
        HirPat::TypeTest {
            binding,
            target,
            sub,
            ..
        } => {
            let target = kestrel_type_infer::compare::resolve_hir_type(query, target);
            let mut payload_path = path.clone();
            payload_path.push(PathElement::Payload(target.clone()));
            if let Some(local) = binding {
                let local_data = &hir.locals[*local];
                bindings.push(Binding {
                    local_id: *local,
                    name: local_data.name.clone(),
                    is_mutable: false,
                    by_ref: Some(false),
                    ty: ResolvedTy::Error,
                    path: payload_path.clone(),
                });
            }
            collect_bindings(cx, *sub, &target, &payload_path, bindings);
        },

        HirPat::Wildcard { .. }
        | HirPat::Literal { .. }
        | HirPat::Range { .. }
        | HirPat::Error { .. } => {
            // No bindings
        },
    }
}

/// Does this or-alternative's head constructor appear in the matched-constructor
/// trail of the leaf? Identifies which alternative an or-pattern matched.
/// Compares variants by entity-name and booleans by value (the same identities
/// the matrix specialized on); looks through `@` / nested heads.
fn or_alternative_matches(
    hir: &HirBody,
    query: &QueryContext<'_>,
    alt: HirPatId,
    matched: &[Constructor],
) -> bool {
    let variant_name = |entity: Entity| query.get::<Name>(entity).map(|n| n.0.clone());
    let matched_variant_name = |c: &Constructor| match c {
        Constructor::Variant { entity, .. } => variant_name(*entity),
        _ => None,
    };
    match &hir.pats[alt] {
        HirPat::Variant { entity, .. } => {
            let name = variant_name(*entity);
            name.is_some() && matched.iter().any(|c| matched_variant_name(c) == name)
        },
        HirPat::ImplicitVariant { name, .. } => {
            let n = name.as_str_or_empty();
            !n.is_empty()
                && matched
                    .iter()
                    .any(|c| matched_variant_name(c).as_deref() == Some(n))
        },
        HirPat::Literal {
            value: HirLiteral::Bool(b),
            ..
        } => matched.iter().any(|c| {
            matches!(
                (c, b),
                (Constructor::True, true) | (Constructor::False, false)
            )
        }),
        HirPat::At { subpattern, .. } => or_alternative_matches(hir, query, *subpattern, matched),
        HirPat::TypeTest { target, .. } => {
            let target = kestrel_type_infer::compare::resolve_hir_type(query, target);
            matched.contains(&Constructor::TypeTest(target))
        },
        _ => false,
    }
}
