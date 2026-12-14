//! # Conformance Completeness Analyzer
//!
//! Checks that types satisfy all requirements of protocols they conform to.
//! When `extend Foo: SomeProtocol`, verifies that Foo (+ extensions) provides
//! all required methods and associated types.
//!
//! ## Diagnostics
//!
//! ### E454 -- `missing_protocol_method` (Error, Correctness)
//! **Message:** "type '{type}' does not implement method '{method}' from protocol '{proto}'"
//!
//! ### E455 -- `missing_associated_type` (Error, Correctness)
//! **Message:** "type '{type}' does not provide associated type '{name}' from protocol '{proto}'"
//!
//! ### E457 -- `where_clause_constraint_not_satisfied` (Error, Correctness)
//! **Message:** "type '{bound}' does not satisfy bound '{proto}' on associated type '{name}'"
//!
//! ### E458 -- `wrong_method_return_type` (Error, Correctness)
//! **Message:** "method '{name}' has wrong return type for protocol '{proto}'"
//!
//! ### E477 -- `wrong_method_receiver_kind` (Error, Correctness)
//! **Message:** "method '{name}' has wrong receiver kind for protocol '{proto}'"
//!
//! ### E460 -- `missing_property_setter` (Error, Correctness)
//! **Message:** "property '{name}' requires a setter to satisfy protocol '{proto}'"
//!
//! ### E405 -- `missing_property_ref_accessor` (Error, Correctness)
//! **Message:** "property '{name}' must lend a reference (`ref`) to satisfy protocol '{proto}'"
//! A `{ ref }` / `{ mutating ref }` requirement met by a computed property
//! without the matching ref accessor (a `get` returns a copy, not the place).
//!
//! ### E462 -- `conflicting_associated_type` (Error, Correctness)
//! **Message:** "conflicting associated type '{name}' inherited by protocol '{proto}'"
//!
//! ### E410 -- `associated_type_equality_not_satisfied` (Error, Correctness)
//! **Message:** "'{type}' binds '{proto}.{name}' to '{actual}', but protocol '{req}' requires '{expected}'"
//! A protocol's `where Self.P.Assoc = X` pins what every conformer binds.
//!
//! ### E464 -- `init_effect_mismatch` (Error, Correctness)
//! **Message:** "init has wrong effect for protocol '{proto}'"
//!
//! ### E469 -- `wrong_parameter_convention` (Error, Correctness)
//! **Message:** "parameter '{param}' of method '{name}' has the wrong convention for protocol '{proto}'"
//!
//! ### E643 -- `unsafe_witness_for_safe_requirement` (Error, Correctness)
//! **Message:** "'{name}' is unsafe, but the requirement it satisfies in protocol '{proto}' is not"
//! Generic code calls the requirement without `unsafe`, so its witness must
//! not need it. Primary label: the witness (`util::entity_span`).
//!
//! ### E644 -- `missing_unsafe_conformance` (Error, Correctness)
//! **Message:** "'{proto}' is an unsafe protocol; write the conformance as `unsafe {proto}`"
//! Primary label: the conformance item (its `ConformanceItem` syntax range).
//!
//! ### E645 -- `unnecessary_unsafe_conformance` (Warning, Usage)
//! **Message:** "'{proto}' is not an unsafe protocol; `unsafe` here has no effect"
//! Primary label: the conformance item.

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};

use crate::context::CompilationContext;
use crate::diagnostic::*;
use crate::traits::{AnalyzerId, CompilationCheck, Describe};
use crate::util;
use kestrel_ast::AstType;
use kestrel_ast_builder::unsafety::{UnsafetyOf, is_unsafe_protocol};
use kestrel_ast_builder::{
    Callable, Computed, ConformanceItem, Conformances, ExtensionTarget, InitEffect,
    MutatingAccessor, MutatingRead, NodeKind, QualifiedTarget, ReceiverKind, Settable,
    TypeAnnotation, TypeParams, WhereClause, WhereConstraint,
};
use kestrel_hecs::Entity;
use kestrel_hir_lower::{LowerCallableReturnType, LowerCallableTypes, LowerTypeAnnotation};
use kestrel_name_res::{
    ConformingProtocols, ExtensionTargetEntity, ExtensionsFor, ProtocolAssociatedTypes,
    ProtocolMembers, ResolveTypePath, TypeMemberSource, TypeMembers, TypeResolution,
    extract_ast_type_args,
};
use kestrel_type_infer::compare::{
    AssocBinding, TypeCompareEnv, TypeCompareResult, compare_hir_types,
};
use kestrel_type_infer::conformance::{resolved_extension_bounds_hold, resolved_satisfies};
use kestrel_type_infer::entailment::constraint_entailed_by;
use kestrel_type_infer::resolve::{WhereClause as ResolvedWhereClause, WhereSubject};
use kestrel_type_infer::result::ResolvedTy;
use kestrel_type_infer::where_clauses::WhereClausesOf;

static DESCRIPTORS: &[DiagnosticDescriptor] = &[
    DiagnosticDescriptor {
        id: "E454",
        name: "missing_protocol_method",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E455",
        name: "missing_associated_type",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E456",
        name: "protocol_property_type_mismatch",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E457",
        name: "where_clause_constraint_not_satisfied",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E458",
        name: "wrong_method_return_type",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E477",
        name: "wrong_method_receiver_kind",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E460",
        name: "missing_property_setter",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E462",
        name: "conflicting_associated_type",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E463",
        name: "ambiguous_method_satisfies_multiple_protocols",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E464",
        name: "init_effect_mismatch",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E632",
        name: "wrong_method_parameter_type",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E469",
        name: "wrong_parameter_convention",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E405",
        name: "missing_property_ref_accessor",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E643",
        name: "unsafe_witness_for_safe_requirement",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E644",
        name: "missing_unsafe_conformance",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
    DiagnosticDescriptor {
        id: "E645",
        name: "unnecessary_unsafe_conformance",
        default_severity: Severity::Warning,
        category: Category::Usage,
    },
    DiagnosticDescriptor {
        id: "E410",
        name: "associated_type_equality_not_satisfied",
        default_severity: Severity::Error,
        category: Category::Correctness,
    },
];

pub struct ConformanceCompletenessAnalyzer;

impl Describe for ConformanceCompletenessAnalyzer {
    fn id(&self) -> AnalyzerId {
        AnalyzerId::ConformanceCompleteness
    }
    fn descriptors(&self) -> &'static [DiagnosticDescriptor] {
        DESCRIPTORS
    }
}

impl CompilationCheck for ConformanceCompletenessAnalyzer {
    fn check(&self, cx: &CompilationContext<'_>) -> Vec<AnalyzeDiagnostic> {
        let mut diags = Vec::new();

        // Walk all entities to find conformance declarations
        check_entity(cx, cx.root, &mut diags);

        diags
    }
}

fn check_entity(cx: &CompilationContext<'_>, entity: Entity, diags: &mut Vec<AnalyzeDiagnostic>) {
    let kind = cx.query.get::<NodeKind>(entity);

    if kind == Some(&NodeKind::Protocol) {
        check_associated_type_conflicts(cx, entity, diags);
    }

    // Check struct/enum declarations with direct conformances
    if matches!(kind, Some(NodeKind::Struct | NodeKind::Enum)) {
        check_type_conformances(cx, entity, entity, diags);
        check_ambiguous_method_satisfaction(cx, entity, diags);
    }

    // Check extensions that add conformances
    if kind == Some(&NodeKind::Extension)
        && let Some(target) = cx.query.query(ExtensionTargetEntity {
            extension: entity,
            root: cx.root,
        })
    {
        // Only check if this extension declares new conformances
        if let Some(conf) = cx.query.get::<Conformances>(entity)
            && !conf.0.is_empty()
        {
            check_extension_conformances(cx, entity, target, diags);
        }
    }

    for &child in cx.query.children_of(entity) {
        check_entity(cx, child, diags);
    }
}

/// Check that a type satisfies all its directly declared protocol conformances.
fn check_type_conformances(
    cx: &CompilationContext<'_>,
    entity: Entity,
    conforming_entity: Entity,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let Some(conformances) = cx.query.get::<Conformances>(conforming_entity) else {
        return;
    };

    for item in &conformances.0 {
        let ConformanceItem::Positive(ast_ty, ..) = item else {
            continue;
        };
        let Some(protocol) = resolve_conformance(cx, ast_ty, conforming_entity) else {
            continue;
        };
        if cx.query.get::<NodeKind>(protocol) != Some(&NodeKind::Protocol) {
            continue;
        }
        check_conformance_unsafety(cx, item, protocol, conforming_entity, diags);

        let proto_param_subs =
            build_proto_param_subs(cx, entity, protocol, ast_ty, conforming_entity);
        check_protocol_requirements(
            cx,
            entity,
            protocol,
            conforming_entity,
            &proto_param_subs,
            diags,
        );
    }
}

/// Check that an extension satisfies the protocol requirements it declares.
fn check_extension_conformances(
    cx: &CompilationContext<'_>,
    extension: Entity,
    target: Entity,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let Some(conformances) = cx.query.get::<Conformances>(extension) else {
        return;
    };

    for item in &conformances.0 {
        let ConformanceItem::Positive(ast_ty, ..) = item else {
            continue;
        };
        let Some(protocol) = resolve_conformance(cx, ast_ty, extension) else {
            continue;
        };
        if cx.query.get::<NodeKind>(protocol) != Some(&NodeKind::Protocol) {
            continue;
        }
        check_conformance_unsafety(cx, item, protocol, extension, diags);

        let proto_param_subs = build_proto_param_subs(cx, target, protocol, ast_ty, extension);
        check_protocol_requirements(cx, target, protocol, extension, &proto_param_subs, diags);
    }
}

/// Check that `type_entity` satisfies all requirements of `protocol`.
/// `decl_entity` is where the conformance was declared (for span reporting).
fn check_protocol_requirements(
    cx: &CompilationContext<'_>,
    type_entity: Entity,
    protocol: Entity,
    decl_entity: Entity,
    proto_param_subs: &[(Entity, ResolvedTy)],
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let type_name = util::entity_name(cx.query, type_entity);
    let decl_span = util::entity_span(cx.query, decl_entity);
    let decl = Some(decl_entity);

    // Collect all method/type names provided by the type and its extensions,
    // plus methods from extensions on protocols the type conforms to whose
    // where clauses are entailed by this conformance's context.
    let provided = collect_provided_members_for_conformance(cx, type_entity, decl_entity);

    let members = cx.query.query(ProtocolMembers {
        protocol,
        root: cx.root,
    });

    // Check callable/property requirements, including inherited ones. Members
    // from protocol extensions are defaults and therefore already satisfy the
    // requirement without an implementation on the conforming type.
    // A default counts only when its extension's `where` clauses hold for
    // this conformance (`extend P where Self: Q` gives `R: P` nothing unless
    // `R: Q`) — the same entailment `provided` applies.
    let context_clauses = collect_context_where_clauses(cx, type_entity, decl_entity);
    let mut subs_cache: HashMap<Entity, HashMap<Entity, ResolvedTy>> = HashMap::new();
    let default_methods: Vec<Entity> = members
        .iter()
        .filter(|member| {
            let Some(extension) = member.extension else {
                return false;
            };
            // An `@existentialOnly` default serves `any P` alone: a concrete
            // conformer still has to implement the requirement.
            if kestrel_ast_builder::attrs::attrs_of(cx.query, member.entity).is_existential_only() {
                return false;
            }
            let subs = subs_cache
                .entry(member.declaring_protocol)
                .or_insert_with(|| {
                    build_protocol_param_substitution(cx, type_entity, member.declaring_protocol)
                });
            extension_clauses_entailed(cx, extension, type_entity, subs, &context_clauses)
        })
        .map(|member| member.entity)
        .collect();

    // A requirement of a protocol `type_entity` only reaches through a
    // CONDITIONAL blanket conformance (`extend Src: Named where Ret = Int64`)
    // binds it only when that conformance holds for this type.
    let concrete_self = matches!(
        cx.query.get::<NodeKind>(type_entity),
        Some(NodeKind::Struct | NodeKind::Enum)
    )
    .then(|| self_type_for_compare(cx, type_entity));
    let applies_cache: RefCell<HashMap<Entity, bool>> = RefCell::new(HashMap::new());
    let applies = |declaring: Entity| {
        let Some(self_ty) = &concrete_self else {
            return true;
        };
        declaring == protocol
            || *applies_cache
                .borrow_mut()
                .entry(declaring)
                .or_insert_with(|| resolved_satisfies(cx.query, self_ty, declaring, cx.root))
    };
    for member in members.iter() {
        if member.extension.is_some() || !applies(member.declaring_protocol) {
            continue;
        }
        let child = member.entity;
        // A protocol method with an inline body is rejected separately by
        // E417 (`protocol_method_has_body`). Emitting E454 in addition would
        // double-flag the same mistake and tell the user to re-implement a
        // method that's already (illegally) implemented. Skip — the body is
        // visible to readers as a (would-be) default, so the conformance is
        // not missing in the sense E454 is meant to flag.
        if cx.query.get::<kestrel_ast_builder::Valued>(child).is_some() {
            continue;
        }
        // An `@unavailable` requirement can never be called, so it needs no
        // witness (attributes design §B6).
        if cx
            .query
            .query(kestrel_ast_builder::attrs::UseRestrictionOf { entity: child })
            .is_some_and(|r| r.kind == kestrel_ast_builder::attrs::RestrictionKind::Unavailable)
        {
            continue;
        }
        let child_kind = cx.query.get::<NodeKind>(child);
        let Some(name) = member_lookup_name(cx, child) else {
            continue;
        };
        let proto_name = util::entity_name(cx.query, member.declaring_protocol);

        match child_kind {
            Some(NodeKind::Function | NodeKind::Subscript | NodeKind::Initializer) => {
                // Required method/init — look for an overload on the impl side
                // whose signature shape (arity + labels) matches the
                // protocol requirement. A name match with the wrong shape
                // is treated as "not implemented" (lib1 parity: the impl
                // only satisfies the requirement if labels + arity line up).
                let proto_call = cx.query.get::<Callable>(child);
                let candidates = provided.methods.get(name.as_str());
                // Every impl overload matching the requirement's shape (arity +
                // labels). Usually 0 or 1; >1 when a type conforms to the SAME
                // parameterized protocol more than once — both `produce()` match
                // arity+labels, but only one matches this instantiation's return
                // type. Prefer the return-type match; fall back to first so a
                // genuine single-conformance return-type typo still surfaces as
                // E458 (not a downgraded E454 "missing method").
                let sig_candidates: Vec<Entity> = candidates
                    .map(|cands| {
                        cands
                            .iter()
                            .copied()
                            .filter(|&c| signatures_match(proto_call, cx.query.get::<Callable>(c)))
                            .collect()
                    })
                    .unwrap_or_default();
                // Overloads on parameter type (`String: Equal[String],
                // Equal[StringSlice]`) are told apart the same way.
                let sig_match = if sig_candidates.len() > 1 {
                    let is_init = matches!(child_kind, Some(NodeKind::Initializer));
                    let fits = |c: Entity| {
                        method_param_types_mismatch(
                            cx,
                            child,
                            c,
                            type_entity,
                            member.declaring_protocol,
                            proto_param_subs,
                            decl,
                        )
                        .is_none()
                            && (is_init
                                || method_return_type_matches(
                                    cx,
                                    child,
                                    c,
                                    type_entity,
                                    member.declaring_protocol,
                                    proto_param_subs,
                                    decl,
                                ))
                    };
                    sig_candidates
                        .iter()
                        .copied()
                        .find(|&c| fits(c))
                        .or_else(|| sig_candidates.first().copied())
                } else {
                    sig_candidates.first().copied()
                };

                let mut matched_impl: Option<Entity> = None;
                if let Some(impl_method) = sig_match {
                    let impl_call = cx.query.get::<Callable>(impl_method);
                    if !receivers_match(proto_call, impl_call) {
                        let impl_span = util::entity_span(cx.query, impl_method);
                        let expected = match proto_call.and_then(|c| c.receiver.as_ref()) {
                            Some(kind) if impl_call.and_then(|c| c.receiver.as_ref()).is_some() => {
                                receiver_word(kind)
                            },
                            Some(_) => "an instance",
                            None => "a static",
                        };
                        diags.push(AnalyzeDiagnostic {
                            descriptor_id: DESCRIPTORS[5].id,
                            severity: DESCRIPTORS[5].default_severity,
                            message: format!(
                                "method '{}' has wrong receiver kind for protocol '{}'",
                                name, proto_name,
                            ),
                            labels: vec![DiagLabel {
                                span: impl_span,
                                message: format!(
                                    "expected {} method to match protocol receiver",
                                    expected,
                                ),
                                is_primary: true,
                            }],
                            notes: vec![],
                        });
                    } else if let Some((param, want)) =
                        first_param_convention_mismatch(proto_call, impl_call)
                    {
                        diags.push(AnalyzeDiagnostic {
                            descriptor_id: DESCRIPTORS[11].id, // E469
                            severity: DESCRIPTORS[11].default_severity,
                            message: format!(
                                "parameter '{}' of method '{}' has the wrong convention for protocol '{}'",
                                param, name, proto_name,
                            ),
                            labels: vec![DiagLabel {
                                span: util::entity_span(cx.query, impl_method),
                                message: format!(
                                    "expected {} parameter '{}' to match the requirement",
                                    param_mode_word(&want),
                                    param,
                                ),
                                is_primary: true,
                            }],
                            notes: vec![],
                        });
                    } else {
                        matched_impl = Some(impl_method);
                    }
                } else if protocol_default_method_matches(cx, &default_methods, child) {
                    // Protocol extension defaults satisfy the requirement.
                    // This covers both `extend P { func req(...) }` and
                    // extension-added conformances like `extend P: Q { ... }`.
                } else {
                    diags.push(AnalyzeDiagnostic {
                        descriptor_id: DESCRIPTORS[0].id,
                        severity: DESCRIPTORS[0].default_severity,
                        message: format!(
                            "type '{}' does not implement method '{}' from protocol '{}'",
                            type_name, name, proto_name,
                        ),
                        labels: vec![DiagLabel {
                            span: decl_span.clone(),
                            message: format!("missing method '{}'", name),
                            is_primary: true,
                        }],
                        notes: vec![],
                    });
                }

                if let Some(impl_method) = matched_impl {
                    check_witness_unsafety(cx, child, impl_method, &name, &proto_name, diags);
                    // Init return types are derived from the effect ((), ()?, () throws E),
                    // so skip the structural return type check — check_init_effect validates
                    // effect compatibility instead. Without this skip, widening (non-failable
                    // satisfying failable) triggers a spurious E458 for () vs Optional[()].
                    check_method_param_types(
                        cx,
                        child,
                        impl_method,
                        type_entity,
                        member.declaring_protocol,
                        proto_param_subs,
                        decl,
                        &name,
                        &proto_name,
                        diags,
                    );
                    if !matches!(child_kind, Some(NodeKind::Initializer)) {
                        check_method_return_type(
                            cx,
                            child,
                            impl_method,
                            type_entity,
                            member.declaring_protocol,
                            proto_param_subs,
                            decl,
                            &name,
                            &proto_name,
                            diags,
                        );
                    }
                    check_init_effect(cx, child, impl_method, &proto_name, diags);
                }
            },
            Some(NodeKind::Field) => {
                // Required property — check if provided with matching type
                if let Some(&field_entity) = provided.fields.get(name.as_str()) {
                    check_witness_unsafety(cx, child, field_entity, &name, &proto_name, diags);
                    // Setter requirement: if the protocol declares `{ get set }`
                    // the impl must also be settable (either a `var` stored
                    // property or a computed property with a `set` accessor).
                    // A `{ get }` requirement reads without changing `self`;
                    // a `modifying` read provider needs a mutable receiver, so
                    // a borrowed witness call could not honor it.
                    if cx.query.has::<MutatingRead>(field_entity) {
                        diags.push(modifying_witness_diag(&name, &proto_name, &decl_span));
                    }
                    // A missing `mutating ref` is the precise report; E460's
                    // "needs a setter" would point at the wrong fix.
                    let ref_diag = missing_ref_accessor_diag(
                        cx,
                        child,
                        field_entity,
                        &name,
                        &proto_name,
                        &decl_span,
                    );
                    let missing_ref = ref_diag.is_some();
                    diags.extend(ref_diag);
                    let proto_needs_set = cx.query.get::<Settable>(child).is_some();
                    let impl_has_set = cx.query.get::<Settable>(field_entity).is_some();
                    if proto_needs_set && !impl_has_set && !missing_ref {
                        diags.push(AnalyzeDiagnostic {
                            descriptor_id: DESCRIPTORS[6].id,
                            severity: DESCRIPTORS[6].default_severity,
                            message: format!(
                                "property '{}' requires a setter to satisfy protocol '{}'",
                                name, proto_name,
                            ),
                            labels: vec![DiagLabel {
                                span: decl_span.clone(),
                                message: format!("missing setter for '{}'", name),
                                is_primary: true,
                            }],
                            notes: vec![],
                        });
                    }
                    // Compare the property types through the full conformance
                    // env (Self → conforming type, protocol params → conformer
                    // params, AND associated-type bindings) — same machinery as
                    // the method-return check. The crude entity-equality compare
                    // this replaced couldn't resolve an assoc-typed requirement
                    // (`var item: Item` witnessed by `var item: T` where
                    // `type Item = T`) → false E456 on generic conformers.
                    if !property_type_compare(
                        cx,
                        child,
                        field_entity,
                        type_entity,
                        protocol,
                        proto_param_subs,
                        decl,
                    )
                    .is_equal_or_unknown()
                    {
                        let field_span = util::entity_span(cx.query, field_entity);
                        diags.push(AnalyzeDiagnostic {
                            descriptor_id: DESCRIPTORS[2].id,
                            severity: DESCRIPTORS[2].default_severity,
                            message: format!(
                                "property '{}' has wrong type for protocol '{}'",
                                name, proto_name,
                            ),
                            labels: vec![DiagLabel {
                                span: field_span,
                                message: "type does not match protocol requirement".to_string(),
                                is_primary: true,
                            }],
                            notes: vec![],
                        });
                    }
                }
            },
            _ => {},
        }
    }

    let associated_types = cx.query.query(ProtocolAssociatedTypes {
        protocol,
        root: cx.root,
    });

    // Check associated type requirements, including inherited ones. Extension
    // aliases are defaults, not obligations.
    for member in &associated_types {
        if member.extension.is_some() || !applies(member.declaring_protocol) {
            continue;
        }
        let child = member.entity;
        let Some(name) = member_lookup_name(cx, child) else {
            continue;
        };
        let proto_name = util::entity_name(cx.query, member.declaring_protocol);

        let has_default = cx.query.get::<TypeAnnotation>(child).is_some()
            || find_protocol_extension_assoc_binding(
                cx,
                protocol,
                member.declaring_protocol,
                &name,
            )
            .is_some();
        // Skip if the type has a type alias with this name but no binding
        // (E442 already reports "requires a type definition")
        let has_incomplete_alias = has_type_alias_by_name(cx, type_entity, &name);
        if !has_default && !has_incomplete_alias && !provided.type_aliases.contains(name.as_str()) {
            diags.push(AnalyzeDiagnostic {
                descriptor_id: DESCRIPTORS[1].id,
                severity: DESCRIPTORS[1].default_severity,
                message: format!(
                    "type '{}' does not provide associated type '{}' from protocol '{}'",
                    type_name, name, proto_name,
                ),
                labels: vec![DiagLabel {
                    span: decl_span.clone(),
                    message: format!("missing associated type '{}'", name),
                    is_primary: true,
                }],
                notes: vec![],
            });
        }
    }

    // Check where clause constraints on the protocol.
    // e.g., `protocol SortedIterator: Iterator where Iterator.Item: Comparable`
    // When BadIterator conforms to SortedIterator and binds Item = NotComparable,
    // verify NotComparable: Comparable.
    check_where_clause_constraints(cx, type_entity, protocol, decl_entity, diags);
    check_pinned_associated_types(cx, type_entity, protocol, decl_entity, diags);
}

/// A type's name for a diagnostic: the nominal or parameter it names.
fn short_type_name(cx: &CompilationContext<'_>, ty: &ResolvedTy) -> String {
    match ty {
        ResolvedTy::Named { entity, .. } | ResolvedTy::Param { entity } => {
            util::entity_name(cx.query, *entity)
        },
        ResolvedTy::Tuple(items) if items.is_empty() => "()".into(),
        ResolvedTy::Never => "!".into(),
        _ => "another type".into(),
    }
}

/// Each `where Self.P.Assoc = X` on `protocol` must hold for the conformer:
/// `Meters: Summable` with `Summable where Self.Addable.Output = Self` needs
/// Meters' `Addable.Output` to be `Meters`.
fn check_pinned_associated_types(
    cx: &CompilationContext<'_>,
    type_entity: Entity,
    protocol: Entity,
    decl_entity: Entity,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    // Pins inherited from a refined protocol bind this conformer too.
    let pins = protocol_closure(cx, protocol)
        .into_iter()
        .flat_map(|proto| {
            self_pins(cx, proto)
                .into_iter()
                .map(move |pin| (proto, pin))
        });
    for (pinning, (assoc, rhs)) in pins {
        let Some(declaring) = cx.query.parent_of(assoc) else {
            continue;
        };
        // No binding is E455's to report.
        let binding = cx.query.query(kestrel_name_res::AssociatedTypeBinding {
            type_entity,
            assoc,
            conformance_source: None,
            root: cx.root,
        });
        let Some((alias, _)) = binding else {
            continue;
        };
        let Some(actual) = cx.query.query(LowerTypeAnnotation {
            entity: alias,
            root: cx.root,
        }) else {
            continue;
        };
        let env = type_compare_env_for_conformance(cx, type_entity, declaring, None);
        let result = compare_hir_types(cx.query, &rhs, &actual, &env);
        let TypeCompareResult::NotEqual { expected, actual } = result else {
            continue;
        };
        let name = member_lookup_name(cx, assoc).unwrap_or_default();
        let assoc_path = format!("{}.{}", util::entity_name(cx.query, declaring), name);
        let descriptor = descriptor("E410");
        diags.push(AnalyzeDiagnostic {
            descriptor_id: descriptor.id,
            severity: descriptor.default_severity,
            message: format!(
                "'{}' binds '{}' to '{}', but protocol '{}' requires '{}'",
                util::entity_name(cx.query, type_entity),
                assoc_path,
                short_type_name(cx, &actual),
                util::entity_name(cx.query, pinning),
                short_type_name(cx, &expected),
            ),
            labels: vec![DiagLabel {
                span: util::entity_span(cx.query, decl_entity),
                message: format!(
                    "'{}' must be '{}'",
                    assoc_path,
                    short_type_name(cx, &expected)
                ),
                is_primary: true,
            }],
            notes: vec![],
        });
    }
}

fn check_associated_type_conflicts(
    cx: &CompilationContext<'_>,
    protocol: Entity,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let Some(conformances) = cx.query.get::<Conformances>(protocol) else {
        return;
    };

    let mut by_name: HashMap<String, Vec<(Entity, Entity)>> = HashMap::new();
    for item in &conformances.0 {
        let ConformanceItem::Positive(ast_ty, ..) = item else {
            continue;
        };
        let Some(parent_protocol) = resolve_conformance(cx, ast_ty, protocol) else {
            continue;
        };
        if cx.query.get::<NodeKind>(parent_protocol) != Some(&NodeKind::Protocol) {
            continue;
        }

        for (assoc, declaring_protocol) in declared_associated_types(cx, parent_protocol) {
            let Some(name) = member_lookup_name(cx, assoc) else {
                continue;
            };
            let entries = by_name.entry(name).or_default();
            if !entries.iter().any(|(entity, _)| *entity == assoc) {
                entries.push((assoc, declaring_protocol));
            }
        }
    }

    let pinned = pinned_self_associated_types(cx, protocol);
    let proto_name = util::entity_name(cx.query, protocol);
    let span = util::entity_span(cx.query, protocol);
    for (name, entries) in by_name {
        if entries.len() < 2 {
            continue;
        }
        // `where Self.Addable.Output = Self, Self.Subtractable.Output = Self`
        // says what each same-named associated type is, so neither the
        // protocol's own uses nor its conformers have to guess.
        if entries.iter().all(|(assoc, _)| pinned.contains(assoc)) {
            continue;
        }

        let protocols: Vec<String> = entries
            .iter()
            .map(|(_, p)| util::entity_name(cx.query, *p))
            .collect();
        diags.push(AnalyzeDiagnostic {
            descriptor_id: DESCRIPTORS[7].id,
            severity: DESCRIPTORS[7].default_severity,
            message: format!(
                "conflicting associated type '{}' inherited by protocol '{}'",
                name, proto_name,
            ),
            labels: vec![DiagLabel {
                span: span.clone(),
                message: format!("conflicting associated type '{}'", name),
                is_primary: true,
            }],
            notes: vec![format!(
                "associated type '{}' is declared by protocols {}",
                name,
                protocols.join(", ")
            )],
        });
    }
}

/// The associated types pinned by `where Self.P.Assoc = X` clauses on a
/// protocol or anything it refines, so a name inherited from several refined
/// protocols is no conflict.
fn pinned_self_associated_types(cx: &CompilationContext<'_>, protocol: Entity) -> HashSet<Entity> {
    protocol_closure(cx, protocol)
        .into_iter()
        .flat_map(|proto| self_pins(cx, proto))
        .map(|(assoc, _)| assoc)
        .collect()
}

/// A protocol's own `where Self.P.Assoc = X` clauses, as `(Assoc, X)`.
fn self_pins(
    cx: &CompilationContext<'_>,
    protocol: Entity,
) -> Vec<(Entity, kestrel_hir::ty::HirTy)> {
    cx.query
        .query(WhereClausesOf {
            entity: protocol,
            root: cx.root,
        })
        .into_iter()
        .filter_map(|clause| match clause {
            ResolvedWhereClause::Equality {
                subject: WhereSubject::Projection { base, assoc },
                rhs,
            } if matches!(*base, WhereSubject::SelfType) => Some((assoc, rhs)),
            _ => None,
        })
        .collect()
}

fn declared_associated_types(
    cx: &CompilationContext<'_>,
    protocol: Entity,
) -> Vec<(Entity, Entity)> {
    let mut out = Vec::new();
    let mut seen_protocols = HashSet::new();
    collect_declared_associated_types(cx, protocol, &mut seen_protocols, &mut out);
    out
}

fn collect_declared_associated_types(
    cx: &CompilationContext<'_>,
    protocol: Entity,
    seen_protocols: &mut HashSet<Entity>,
    out: &mut Vec<(Entity, Entity)>,
) {
    if !seen_protocols.insert(protocol) {
        return;
    }

    for child in util::children_of_kind(cx.query, protocol, NodeKind::TypeAlias) {
        if cx.query.get::<QualifiedTarget>(child).is_none() {
            out.push((child, protocol));
        }
    }

    let Some(conformances) = cx.query.get::<Conformances>(protocol) else {
        return;
    };
    for item in &conformances.0 {
        let ConformanceItem::Positive(ast_ty, ..) = item else {
            continue;
        };
        let Some(parent_protocol) = resolve_conformance(cx, ast_ty, protocol) else {
            continue;
        };
        if cx.query.get::<NodeKind>(parent_protocol) == Some(&NodeKind::Protocol) {
            collect_declared_associated_types(cx, parent_protocol, seen_protocols, out);
        }
    }
}

/// Check that the type's associated type bindings satisfy protocol where clause constraints.
fn check_where_clause_constraints(
    cx: &CompilationContext<'_>,
    type_entity: Entity,
    protocol: Entity,
    decl_entity: Entity,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let Some(wc) = cx.query.get::<WhereClause>(protocol) else {
        return;
    };

    let decl_span = util::entity_span(cx.query, decl_entity);

    for constraint in &wc.0 {
        let WhereConstraint::Bound {
            subject, protocols, ..
        } = constraint
        else {
            continue;
        };

        // We care about associated type bounds like `Iterator.Item: Comparable`.
        // The subject is a multi-segment path where the last segment is the assoc type name.
        let kestrel_ast::AstType::Named { segments, .. } = subject else {
            continue;
        };
        if segments.len() < 2 {
            continue;
        }
        let assoc_type_name = &segments.last().unwrap().name;

        // Find what the conforming type binds this associated type to
        let bound_entity = find_type_alias_binding(cx, type_entity, assoc_type_name);
        let Some(bound_entity) = bound_entity else {
            continue; // No binding found — E455 already handles missing assoc types
        };

        // Get the TypeAnnotation to find what concrete type is bound
        let Some(type_ann) = cx.query.get::<TypeAnnotation>(bound_entity) else {
            continue;
        };

        // Resolve the bound type to an entity
        let Some(bound_type_entity) = resolve_type_entity(cx, &type_ann.0, type_entity) else {
            continue;
        };

        // Check each required protocol constraint
        let bound_conforming = cx.query.query(ConformingProtocols {
            entity: bound_type_entity,
            root: cx.root,
        });

        for req_proto_ast in protocols {
            let Some(req_proto_entity) = resolve_type_entity(cx, req_proto_ast, protocol) else {
                continue;
            };
            if cx.query.get::<NodeKind>(req_proto_entity) != Some(&NodeKind::Protocol) {
                continue;
            }

            if !bound_conforming.contains(&req_proto_entity) {
                let bound_type_name = util::entity_name(cx.query, bound_type_entity);
                let req_proto_name = util::entity_name(cx.query, req_proto_entity);
                diags.push(AnalyzeDiagnostic {
                    descriptor_id: DESCRIPTORS[3].id,
                    severity: DESCRIPTORS[3].default_severity,
                    message: format!(
                        "type '{}' does not satisfy bound '{}' on associated type '{}'",
                        bound_type_name, req_proto_name, assoc_type_name,
                    ),
                    labels: vec![DiagLabel {
                        span: decl_span.clone(),
                        message: format!(
                            "'{}' bound to '{}' which does not conform to '{}'",
                            assoc_type_name, bound_type_name, req_proto_name,
                        ),
                        is_primary: true,
                    }],
                    notes: vec![],
                });
            }
        }
    }
}

/// Find the type alias entity that binds an associated type name for a type.
/// Searches the type's direct children and its extensions.
fn find_type_alias_binding(
    cx: &CompilationContext<'_>,
    type_entity: Entity,
    assoc_name: &str,
) -> Option<Entity> {
    // Search direct children, then extensions. Only aliases with a concrete
    // RHS (TypeAnnotation) bind.
    let bound_alias = |child: &Entity| cx.query.get::<TypeAnnotation>(*child).is_some();
    let direct =
        util::children_named_of_kind(cx.query, type_entity, assoc_name, NodeKind::TypeAlias)
            .into_iter()
            .find(|c| bound_alias(c));
    if direct.is_some() {
        return direct;
    }

    let extensions = cx.query.query(ExtensionsFor {
        target: type_entity,
        root: cx.root,
    });
    for ext in &extensions {
        let found = util::children_named_of_kind(cx.query, *ext, assoc_name, NodeKind::TypeAlias)
            .into_iter()
            .find(|c| bound_alias(c));
        if found.is_some() {
            return found;
        }
    }
    None
}

fn protocol_default_method_matches(
    cx: &CompilationContext<'_>,
    default_methods: &[Entity],
    requirement: Entity,
) -> bool {
    let Some(req_name) = member_lookup_name(cx, requirement) else {
        return false;
    };
    let req_call = cx.query.get::<Callable>(requirement);
    default_methods.iter().any(|&default| {
        member_lookup_name(cx, default).is_some_and(|name| name == req_name)
            && signatures_match(req_call, cx.query.get::<Callable>(default))
            && receivers_match(req_call, cx.query.get::<Callable>(default))
            && first_param_convention_mismatch(req_call, cx.query.get::<Callable>(default))
                .is_none()
    })
}

fn protocol_closure(cx: &CompilationContext<'_>, protocol: Entity) -> Vec<Entity> {
    let mut protocols = vec![protocol];
    protocols.extend(cx.query.query(ConformingProtocols {
        entity: protocol,
        root: cx.root,
    }));
    protocols
}

fn find_protocol_extension_assoc_binding(
    cx: &CompilationContext<'_>,
    protocol: Entity,
    assoc_protocol: Entity,
    assoc_name: &str,
) -> Option<AstType> {
    for target in protocol_closure(cx, protocol) {
        let extensions = cx.query.query(ExtensionsFor {
            target,
            root: cx.root,
        });
        for ext in extensions {
            for child in
                util::children_named_of_kind(cx.query, ext, assoc_name, NodeKind::TypeAlias)
            {
                let Some(ann) = cx.query.get::<TypeAnnotation>(child) else {
                    continue;
                };

                let matches_protocol = match cx.query.get::<QualifiedTarget>(child) {
                    Some(_) => resolve_qualified_target(cx, child) == Some(assoc_protocol),
                    None => target == assoc_protocol,
                };
                if matches_protocol {
                    return Some(ann.0.clone());
                }
            }
        }
    }
    None
}

fn resolve_qualified_target(cx: &CompilationContext<'_>, alias: Entity) -> Option<Entity> {
    let target = cx.query.get::<QualifiedTarget>(alias)?;
    let AstType::Named { segments, .. } = &target.0 else {
        return None;
    };
    let path = segments.iter().map(|s| s.name.clone()).collect();
    let context = cx.query.parent_of(alias).unwrap_or(cx.root);
    match cx.query.query(ResolveTypePath {
        segments: path,
        context,
        root: cx.root,
    }) {
        TypeResolution::Found(entity) => Some(entity),
        _ => None,
    }
}

/// Check that an impl method's return type matches the protocol method's.
/// Return annotations are lowered to HIR and compared after substituting the
/// conforming type for `Self` and resolving associated-type bindings.
/// Check that an impl init's effect is compatible with the protocol requirement.
/// Non-effectful satisfies effectful (widening), but not the reverse.
fn check_init_effect(
    cx: &CompilationContext<'_>,
    proto_member: Entity,
    impl_member: Entity,
    proto_name: &str,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let proto_effect = cx.query.get::<InitEffect>(proto_member);
    let impl_effect = cx.query.get::<InitEffect>(impl_member);

    // Only relevant when at least one side has an effect
    if proto_effect.is_none() && impl_effect.is_none() {
        return;
    }

    let compatible = match (proto_effect, impl_effect) {
        (None, None) => true,
        // Widening: non-effectful satisfies effectful
        (Some(InitEffect::Failable), None) => true,
        (Some(InitEffect::Throwing), None) => true,
        // Same effect
        (Some(InitEffect::Failable), Some(InitEffect::Failable)) => true,
        (Some(InitEffect::Throwing), Some(InitEffect::Throwing)) => true,
        // All other combinations are incompatible
        _ => false,
    };

    if !compatible {
        let expected = match proto_effect {
            None => "non-failable init",
            Some(InitEffect::Failable) => "failable init (init()?)",
            Some(InitEffect::Throwing) => "throwing init (init() throws E)",
        };
        let found = match impl_effect {
            None => "non-failable init",
            Some(InitEffect::Failable) => "failable init (init()?)",
            Some(InitEffect::Throwing) => "throwing init (init() throws E)",
        };
        diags.push(AnalyzeDiagnostic {
            descriptor_id: DESCRIPTORS[9].id, // E464
            severity: DESCRIPTORS[9].default_severity,
            message: format!(
                "init has wrong effect for protocol '{}': expected {}, found {}",
                proto_name, expected, found,
            ),
            labels: vec![DiagLabel {
                span: util::entity_span(cx.query, impl_member),
                message: format!("expected {} here", expected),
                is_primary: true,
            }],
            notes: vec![],
        });
    }
}

/// True if `impl_method`'s return type satisfies `proto_method`'s requirement
/// under this conformance's protocol-param substitutions.
///
/// Shared by the E458 check and by impl-candidate selection: a type that
/// conforms to the SAME parameterized protocol more than once (e.g.
/// `Producer[Int64]` + `Producer[Int32]`) contributes several `produce()`
/// methods that match the requirement by arity+labels, but only one matches
/// THIS instantiation's substituted return type.
fn method_return_type_matches(
    cx: &CompilationContext<'_>,
    proto_method: Entity,
    impl_method: Entity,
    type_entity: Entity,
    protocol: Entity,
    proto_param_subs: &[(Entity, ResolvedTy)],
    decl: Option<Entity>,
) -> bool {
    method_return_type_compare(
        cx,
        proto_method,
        impl_method,
        type_entity,
        protocol,
        proto_param_subs,
        decl,
    )
    .is_equal_or_unknown()
}

/// The full compare result, so the E458 reporter can inspect the normalized
/// shapes (the ref-return note needs to know a `&T`/`T` or `&`/`&mutating`
/// mismatch from an ordinary type mismatch).
/// Compare a protocol property requirement's type against the witness field's
/// type through the conformance env (Self → conformer, protocol params →
/// conformer params, associated-type bindings). Mirrors
/// [`method_return_type_compare`] for properties; a property has no method-level
/// type params. `Unknown` (unresolvable) is treated as a match by the caller.
fn property_type_compare(
    cx: &CompilationContext<'_>,
    proto_field: Entity,
    impl_field: Entity,
    type_entity: Entity,
    protocol: Entity,
    proto_param_subs: &[(Entity, ResolvedTy)],
    decl: Option<Entity>,
) -> TypeCompareResult {
    let expected = cx.query.query(LowerTypeAnnotation {
        entity: proto_field,
        root: cx.root,
    });
    let actual = cx.query.query(LowerTypeAnnotation {
        entity: impl_field,
        root: cx.root,
    });
    let (Some(expected), Some(actual)) = (expected, actual) else {
        return TypeCompareResult::Unknown;
    };
    let mut env = type_compare_env_for_conformance(cx, type_entity, protocol, decl);
    for (entity, ty) in proto_param_subs {
        env.param_subs.push((*entity, ty.clone()));
    }
    compare_hir_types(cx.query, &expected, &actual, &env)
}

fn method_return_type_compare(
    cx: &CompilationContext<'_>,
    proto_method: Entity,
    impl_method: Entity,
    type_entity: Entity,
    protocol: Entity,
    proto_param_subs: &[(Entity, ResolvedTy)],
    decl: Option<Entity>,
) -> TypeCompareResult {
    let expected = cx.query.query(LowerCallableReturnType {
        entity: proto_method,
        root: cx.root,
    });
    let actual = cx.query.query(LowerCallableReturnType {
        entity: impl_method,
        root: cx.root,
    });
    let env = method_compare_env(
        cx,
        proto_method,
        impl_method,
        type_entity,
        protocol,
        proto_param_subs,
        decl,
    );
    compare_hir_types(cx.query, &expected, &actual, &env)
}

/// The comparison environment for a requirement against its witness: the
/// conformance's `Self` and associated types, the protocol's type params
/// mapped to the conforming type's, and method-level type params aligned
/// positionally. Shared by the return- and parameter-type checks.
fn method_compare_env(
    cx: &CompilationContext<'_>,
    proto_method: Entity,
    impl_method: Entity,
    type_entity: Entity,
    protocol: Entity,
    proto_param_subs: &[(Entity, ResolvedTy)],
    decl: Option<Entity>,
) -> TypeCompareEnv {
    let mut env = type_compare_env_for_conformance(cx, type_entity, protocol, decl);
    // A witness declared in an extension speaks that extension's vocabulary:
    // `extend RcBox[Account]` fixes `RcBox`'s `T` to `Account`, and
    // `extend Range[T]` names its own `T`. Map the conforming type's params
    // to the extension's target args (positionally when none are written).
    if let Some(parent) = cx.query.parent_of(impl_method)
        && parent != type_entity
        && cx.query.get::<NodeKind>(parent) == Some(&NodeKind::Extension)
    {
        let type_params = cx
            .query
            .get::<TypeParams>(type_entity)
            .map(|tp| tp.0.clone())
            .unwrap_or_default();
        // The target's args as lowering sees them: written args, padded with
        // the declared defaults (`extend Array[T]` is `Array[T, GlobalAllocator]`),
        // aliases expanded. Empty when none are written (`extend Range`).
        // Nominal targets only: a tuple or ref target's `Self` is structural.
        let target_args: Vec<ResolvedTy> = cx
            .query
            .query(kestrel_hir_lower::LowerExtensionTargetTypeArgs {
                extension: parent,
                root: cx.root,
            })
            .filter(|_| {
                matches!(
                    cx.query.get::<ExtensionTarget>(parent),
                    Some(ExtensionTarget(
                        AstType::Named { .. }
                            | AstType::Array(..)
                            | AstType::Optional(..)
                            | AstType::Dictionary(..)
                    ))
                )
            })
            .unwrap_or_default()
            .iter()
            .map(|a| kestrel_type_infer::compare::resolve_hir_type(cx.query, a))
            .collect();
        // The extension's own params map positionally, exactly as
        // `build_proto_param_subs` maps them for the protocol's args.
        let ext_params = cx
            .query
            .get::<TypeParams>(parent)
            .map(|tp| tp.0.clone())
            .unwrap_or_default();
        for (&e, &t) in ext_params.iter().zip(type_params.iter()) {
            env.param_subs.push((e, ResolvedTy::Param { entity: t }));
        }
        // A concrete target arg fixes the type's param (`RcBox[Account]`),
        // and `Self` is that specialization (`param_subs` do not rewrite
        // `self_ty`).
        let mut specialized = false;
        for (&t, ty) in type_params.iter().zip(target_args.iter()) {
            if !matches!(ty, ResolvedTy::Param { .. } | ResolvedTy::Error) {
                env.param_subs.push((t, ty.clone()));
                specialized = true;
            }
        }
        if specialized {
            env.self_ty = Some(ResolvedTy::Named {
                entity: type_entity,
                args: target_args,
            });
        }
    }
    // A requirement inherited through a refinement (`Equatable: Equal`) can
    // name a protocol param the conformance never bound; it compares as
    // unknown rather than as a mismatch.
    let declared: Vec<Entity> = cx
        .query
        .get::<TypeParams>(protocol)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    for p in declared {
        if !proto_param_subs.iter().any(|(e, _)| *e == p) {
            env.param_subs.push((p, ResolvedTy::Error));
        }
    }

    // Map protocol-level type parameters to the conforming type's params.
    // e.g. for `Array[T]: Slice[T]`, maps Slice's T → Array's T so that
    // `ArraySlice[Proto_T]` and `ArraySlice[Impl_T]` compare equal.
    for (entity, ty) in proto_param_subs {
        env.param_subs.push((*entity, ty.clone()));
    }

    // Align method-level type parameters. `func make[U] -> U` on the protocol
    // and impl have distinct `U` entities, so the returns compare unequal
    // without this mapping. Matched positionally; if arities differ the
    // signature analyzer (E457) has already reported that.
    let proto_params: Vec<Entity> = cx
        .query
        .get::<TypeParams>(proto_method)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    let impl_params: Vec<Entity> = cx
        .query
        .get::<TypeParams>(impl_method)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    for (&proto_param, &impl_param) in proto_params.iter().zip(impl_params.iter()) {
        env.param_subs
            .push((proto_param, ResolvedTy::Param { entity: impl_param }));
    }
    env
}

/// Index of the first witness parameter whose type provably differs from the
/// requirement's, if any.
fn method_param_types_mismatch(
    cx: &CompilationContext<'_>,
    proto_method: Entity,
    impl_method: Entity,
    type_entity: Entity,
    protocol: Entity,
    proto_param_subs: &[(Entity, ResolvedTy)],
    decl: Option<Entity>,
) -> Option<usize> {
    let lower = |entity| {
        cx.query.query(LowerCallableTypes {
            entity,
            root: cx.root,
        })
    };
    let (Some(expected), Some(actual)) = (lower(proto_method), lower(impl_method)) else {
        return None;
    };
    let env = method_compare_env(
        cx,
        proto_method,
        impl_method,
        type_entity,
        protocol,
        proto_param_subs,
        decl,
    );
    expected.iter().zip(actual.iter()).position(|(e, a)| {
        let (Some(e), Some(a)) = (e, a) else {
            return false;
        };
        !compare_hir_types(cx.query, e, a, &env).is_equal_or_unknown()
    })
}

/// E632: a witness parameter whose type is not the requirement's
/// (`f(x: String)` for `f(x: Int64)`). Arity and labels already matched;
/// this used to be all that was checked, and the call passed an `Int64`
/// where a `String` was expected.
fn check_method_param_types(
    cx: &CompilationContext<'_>,
    proto_method: Entity,
    impl_method: Entity,
    type_entity: Entity,
    protocol: Entity,
    proto_param_subs: &[(Entity, ResolvedTy)],
    decl: Option<Entity>,
    method_name: &str,
    proto_name: &str,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let Some(index) = method_param_types_mismatch(
        cx,
        proto_method,
        impl_method,
        type_entity,
        protocol,
        proto_param_subs,
        decl,
    ) else {
        return;
    };
    let param = cx
        .query
        .get::<Callable>(impl_method)
        .and_then(|c| c.params.get(index))
        .map(|p| p.name.clone())
        .unwrap_or_default();
    diags.push(AnalyzeDiagnostic {
        descriptor_id: DESCRIPTORS[10].id,
        severity: DESCRIPTORS[10].default_severity,
        message: format!(
            "parameter '{param}' of method '{method_name}' has the wrong type for protocol \
             '{proto_name}'"
        ),
        labels: vec![DiagLabel {
            span: util::entity_span(cx.query, impl_method),
            message: "parameter type does not match the requirement".into(),
            is_primary: true,
        }],
        notes: vec![],
    });
}

fn check_method_return_type(
    cx: &CompilationContext<'_>,
    proto_method: Entity,
    impl_method: Entity,
    type_entity: Entity,
    protocol: Entity,
    proto_param_subs: &[(Entity, ResolvedTy)],
    decl: Option<Entity>,
    method_name: &str,
    proto_name: &str,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let result = method_return_type_compare(
        cx,
        proto_method,
        impl_method,
        type_entity,
        protocol,
        proto_param_subs,
        decl,
    );
    if result.is_equal_or_unknown() {
        return;
    }
    // A ref involved in a return mismatch gets an ABI explainer: a borrow
    // return (`-> &T`, raw pointer) and an owned return differ in calling
    // convention, so near-miss witnesses must not silently "almost" match.
    let mut notes = vec![];
    if let TypeCompareResult::NotEqual { expected, actual } = &result
        && (matches!(expected, ResolvedTy::Ref { .. }) || matches!(actual, ResolvedTy::Ref { .. }))
    {
        notes.push(
            "reference returns must match the requirement exactly in shape and mutability: \
             `-> &T` is a borrow return (a `-> T` impl cannot witness it, and vice versa), \
             and `&` never matches `&mutating`"
                .to_string(),
        );
    }
    let impl_span = util::entity_span(cx.query, impl_method);
    diags.push(AnalyzeDiagnostic {
        descriptor_id: DESCRIPTORS[4].id,
        severity: DESCRIPTORS[4].default_severity,
        message: format!(
            "method '{}' has wrong return type for protocol '{}'",
            method_name, proto_name,
        ),
        labels: vec![DiagLabel {
            span: impl_span,
            message: "wrong return type".into(),
            is_primary: true,
        }],
        notes,
    });
}

/// `decl` is the block declaring this conformance, when known: its own
/// `type Output = …` binds the associated type for THIS conformance, which
/// matters when a type conforms to one protocol twice (`Instant:
/// Subtractable[Duration]` and `Subtractable[Instant]` bind different
/// `Output`s in sibling extensions).
fn type_compare_env_for_conformance(
    cx: &CompilationContext<'_>,
    type_entity: Entity,
    protocol: Entity,
    decl: Option<Entity>,
) -> TypeCompareEnv {
    let assoc_bindings = cx
        .query
        .query(ProtocolAssociatedTypes {
            protocol,
            root: cx.root,
        })
        .into_iter()
        .filter_map(|member| {
            let name = member_lookup_name(cx, member.entity)?;
            let binding = cx
                .query
                .query(kestrel_name_res::AssociatedTypeBinding {
                    type_entity,
                    assoc: member.entity,
                    conformance_source: decl,
                    root: cx.root,
                })
                .map(|(alias, _)| alias);
            let ty = if let Some(binding) = binding {
                cx.query.query(LowerTypeAnnotation {
                    entity: binding,
                    root: cx.root,
                })?
            } else {
                cx.query.query(LowerTypeAnnotation {
                    entity: member.entity,
                    root: cx.root,
                })?
            };
            Some(AssocBinding {
                assoc: member.entity,
                name,
                ty,
            })
        })
        .collect();

    TypeCompareEnv {
        self_ty: Some(self_type_for_compare(cx, type_entity)),
        assoc_bindings,
        param_subs: Vec::new(),
    }
}

fn self_type_for_compare(cx: &CompilationContext<'_>, type_entity: Entity) -> ResolvedTy {
    // Structural conformers (`extend (): P`, `extend !: P`) target the synthetic
    // `lang.()` / `lang.!` entity, but `Self` must normalize to the STRUCTURAL
    // ResolvedTy (`Tuple([])` / `Never`) — a witness spelling `()`/`!` directly
    // lowers to that, so a `Named(lang.())` self would never compare equal and a
    // `-> Self` requirement false-fires E458 (#215).
    match cx.query.get::<kestrel_ast_builder::LangType>(type_entity) {
        Some(kestrel_ast_builder::LangType::Unit) => return ResolvedTy::Tuple(Vec::new()),
        Some(kestrel_ast_builder::LangType::Never) => return ResolvedTy::Never,
        _ => {},
    }
    // `extend &T: P` / `extend &mutating T: P`: `Self` is the reference
    // `&T` itself, structurally, like `()` and `!` above.
    if let Some(mutating) = kestrel_name_res::extensions::lang_ref_mutability(cx.query, type_entity)
        && let Some(&pointee) = cx
            .query
            .get::<TypeParams>(type_entity)
            .and_then(|tp| tp.0.first())
    {
        return ResolvedTy::Ref {
            pointee: Box::new(ResolvedTy::Param { entity: pointee }),
            mutating,
        };
    }
    let args: Vec<ResolvedTy> = cx
        .query
        .get::<TypeParams>(type_entity)
        .map(|params| {
            params
                .0
                .iter()
                .map(|&entity| ResolvedTy::Param { entity })
                .collect()
        })
        .unwrap_or_default();
    // `extend (X, Y): P`: `Self` is the tuple `(X, Y)` of the synthetic
    // `lang.(,)`'s params — the params the extension's names bind to.
    if kestrel_name_res::extensions::lang_tuple_arity(cx.query, type_entity).is_some() {
        return ResolvedTy::Tuple(args);
    }
    ResolvedTy::Named {
        entity: type_entity,
        args,
    }
}

/// Build substitutions that map a protocol's type parameters to the conforming
/// type's type parameters, based on the conformance declaration's type args.
///
/// For `extend Array[T]: Slice[T]`, maps Slice's `T` → Array's `T`.
/// For `extend Dictionary[K, V]: Slice[V]`, maps Slice's `T` → Dictionary's `V`.
fn build_proto_param_subs(
    cx: &CompilationContext<'_>,
    type_entity: Entity,
    protocol: Entity,
    conformance_ast_ty: &AstType,
    decl_entity: Entity,
) -> Vec<(Entity, ResolvedTy)> {
    let proto_params = cx
        .query
        .get::<TypeParams>(protocol)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    if proto_params.is_empty() {
        return Vec::new();
    }

    let ast_type_args = extract_ast_type_args(conformance_ast_ty);

    // When no type args are written (e.g. `Array[T]: Slice` instead of
    // `Array[T]: Slice[T]`), fall back to positional mapping: protocol
    // param 0 → struct param 0, etc.
    if ast_type_args.is_empty() {
        let type_params = cx
            .query
            .get::<TypeParams>(type_entity)
            .map(|tp| tp.0.clone())
            .unwrap_or_default();
        let mut subs: Vec<(Entity, ResolvedTy)> = proto_params
            .iter()
            .zip(type_params.iter())
            .filter(|&(&pp, _)| default_type_arg(cx, pp, type_entity).is_none())
            .map(|(&pp, &tp)| (pp, ResolvedTy::Param { entity: tp }))
            .collect();
        add_default_type_args(cx, &proto_params, type_entity, &mut subs);
        return subs;
    }

    // If the conformance is on an extension, its type params are distinct
    // entities from the struct's. Build a mapping so resolved extension params
    // are translated to the corresponding struct params.
    let ext_to_struct: HashMap<Entity, Entity> = if decl_entity != type_entity
        && cx.query.get::<NodeKind>(decl_entity) == Some(&NodeKind::Extension)
    {
        let ext_params = cx
            .query
            .get::<TypeParams>(decl_entity)
            .map(|tp| &tp.0[..])
            .unwrap_or(&[]);
        let struct_params = cx
            .query
            .get::<TypeParams>(type_entity)
            .map(|tp| &tp.0[..])
            .unwrap_or(&[]);
        ext_params
            .iter()
            .zip(struct_params.iter())
            .map(|(&e, &s)| (e, s))
            .collect()
    } else {
        HashMap::new()
    };

    let mut subs = Vec::new();
    for (&proto_param, ast_arg) in proto_params.iter().zip(ast_type_args.iter()) {
        if let Some(resolved) =
            resolve_conformance_type_arg(cx, ast_arg, decl_entity, &ext_to_struct)
        {
            subs.push((proto_param, resolved));
        }
    }
    add_default_type_args(cx, &proto_params, type_entity, &mut subs);
    subs
}

/// A protocol type param's declared default as the conforming type sees it:
/// `Addable[Other = Self]` defaults `Other` to the conforming type itself.
fn default_type_arg(
    cx: &CompilationContext<'_>,
    proto_param: Entity,
    type_entity: Entity,
) -> Option<ResolvedTy> {
    let ast = &cx.query.get::<TypeAnnotation>(proto_param)?.0;
    if let AstType::Named { segments, .. } = ast
        && let [only] = &segments[..]
        && only.name == "Self"
        && only.type_args.is_empty()
    {
        return Some(self_type_for_compare(cx, type_entity));
    }
    let owner = cx.query.parent_of(proto_param)?;
    resolve_conformance_type_arg(cx, ast, owner, &HashMap::new())
}

/// Fill every protocol type param no written argument covered with its
/// declared default (`: Addable` is `: Addable[Self]`).
fn add_default_type_args(
    cx: &CompilationContext<'_>,
    proto_params: &[Entity],
    type_entity: Entity,
    subs: &mut Vec<(Entity, ResolvedTy)>,
) {
    for &pp in proto_params {
        if subs.iter().any(|(p, _)| *p == pp) {
            continue;
        }
        if let Some(ty) = default_type_arg(cx, pp, type_entity) {
            subs.push((pp, ty));
        }
    }
}

/// Resolve a single AST type argument from a conformance declaration to a
/// `ResolvedTy`, mapping extension type params to struct type params via
/// `ext_to_struct`.
fn resolve_conformance_type_arg(
    cx: &CompilationContext<'_>,
    ast_ty: &AstType,
    context: Entity,
    ext_to_struct: &HashMap<Entity, Entity>,
) -> Option<ResolvedTy> {
    match ast_ty {
        AstType::Named { segments, .. } => {
            let seg_names: Vec<String> = segments.iter().map(|s| s.name.clone()).collect();
            match cx.query.query(ResolveTypePath {
                segments: seg_names,
                context,
                root: cx.root,
            }) {
                TypeResolution::Found(entity) => {
                    // Remap extension params to the struct's params
                    let entity = ext_to_struct.get(&entity).copied().unwrap_or(entity);
                    if cx.query.get::<NodeKind>(entity) == Some(&NodeKind::TypeParameter) {
                        return Some(ResolvedTy::Param { entity });
                    }
                    let type_args = segments
                        .last()
                        .map(|s| s.type_args.as_slice())
                        .unwrap_or(&[]);
                    let mut args: Vec<ResolvedTy> = type_args
                        .iter()
                        .filter_map(|arg| {
                            resolve_conformance_type_arg(cx, arg, context, ext_to_struct)
                        })
                        .collect();
                    pad_with_declared_defaults(cx, entity, &mut args);
                    // An alias names its target (`GlobalAllocator` is
                    // `SystemAllocator`, `ArrayOf[T]` is `Array[T]`), which is
                    // what the method's lowered types carry.
                    if let Some(target) = expand_alias(cx, entity, &args) {
                        return Some(target);
                    }
                    Some(ResolvedTy::Named { entity, args })
                },
                _ => None,
            }
        },
        AstType::Tuple(elems, _) => {
            let resolved: Vec<ResolvedTy> = elems
                .iter()
                .filter_map(|e| resolve_conformance_type_arg(cx, e, context, ext_to_struct))
                .collect();
            Some(ResolvedTy::Tuple(resolved))
        },
        AstType::Function {
            kind,
            params,
            param_conventions,
            return_type,
            ..
        } => {
            let params: Vec<ResolvedTy> = params
                .iter()
                .filter_map(|p| resolve_conformance_type_arg(cx, p, context, ext_to_struct))
                .collect();
            let ret = resolve_conformance_type_arg(cx, return_type, context, ext_to_struct)?;
            Some(ResolvedTy::Function {
                kind: *kind,
                params,
                conventions: param_conventions.clone(),
                ret: Box::new(ret),
            })
        },
        AstType::Unit(_) => Some(ResolvedTy::Tuple(Vec::new())),
        AstType::Never(_) => Some(ResolvedTy::Never),
        _ => None,
    }
}

/// The target of type alias `entity` at `args`: the alias's annotation,
/// resolved from the alias's own scope, with its params replaced by `args`
/// (`type Pair[T] = Tuple2[T, T]` at `[Int64]` is `Tuple2[Int64, Int64]`).
/// `None` for anything but an alias with a target.
fn expand_alias(
    cx: &CompilationContext<'_>,
    entity: Entity,
    args: &[ResolvedTy],
) -> Option<ResolvedTy> {
    if cx.query.get::<NodeKind>(entity) != Some(&NodeKind::TypeAlias) {
        return None;
    }
    let target = cx
        .query
        .get::<TypeAnnotation>(entity)
        .map(|a| a.0.clone())?;
    let target = resolve_conformance_type_arg(cx, &target, entity, &HashMap::new())?;
    let params = cx
        .query
        .get::<TypeParams>(entity)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    Some(kestrel_type_infer::substitute_resolved_ty(
        &target, &params, args,
    ))
}

/// Fill the trailing params of `entity` that `args` leaves out with their
/// declared defaults (`String` is `String[GlobalAllocator]`), as every other
/// annotation does, so it compares equal to the method's `String`.
fn pad_with_declared_defaults(
    cx: &CompilationContext<'_>,
    entity: Entity,
    args: &mut Vec<ResolvedTy>,
) {
    let params = cx
        .query
        .get::<TypeParams>(entity)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    for &param in params.iter().skip(args.len()) {
        let Some(ast) = cx.query.get::<TypeAnnotation>(param).map(|a| a.0.clone()) else {
            return;
        };
        let Some(ty) = resolve_conformance_type_arg(cx, &ast, entity, &HashMap::new()) else {
            return;
        };
        args.push(ty);
    }
}

/// Resolve an AstType to an entity for type comparison. `Self` stays
/// unresolved, as it always has here: in a protocol requirement it means the
/// conformer, not the declaring protocol.
fn resolve_type_entity(
    cx: &CompilationContext<'_>,
    ast_ty: &kestrel_ast::AstType,
    context: Entity,
) -> Option<Entity> {
    match kestrel_name_res::resolve_annotation(cx.query, ast_ty, context, cx.root) {
        TypeResolution::Found(entity) => Some(entity),
        _ => None,
    }
}

/// Protocol and impl signatures agree on arity and parameter labels.
/// Types are checked separately by `check_method_return_type`; param types
/// aren't compared here because type-param / Self substitution isn't modeled
/// by entity equality.
/// E405 when the protocol property `requirement` requires `ref` / `mutating
/// ref` and the computed `witness` lacks the matching accessor. A stored
/// field lends itself in place (witness_lower synthesizes the accessor);
/// a stored `let` missing `mutating ref` is already E460 (no setter).
fn missing_ref_accessor_diag(
    cx: &CompilationContext<'_>,
    requirement: Entity,
    witness: Entity,
    name: &str,
    proto_name: &str,
    decl_span: &kestrel_span::Span,
) -> Option<AnalyzeDiagnostic> {
    if !cx.query.has::<Computed>(witness) {
        return None;
    }
    let ref_kinds = |e: Entity| -> Vec<bool> {
        cx.query
            .children_of(e)
            .iter()
            .filter(|&&c| cx.query.get::<NodeKind>(c) == Some(&NodeKind::RefAccessor))
            .map(|&c| cx.query.has::<MutatingAccessor>(c))
            .collect()
    };
    let provided = ref_kinds(witness);
    let missing = ref_kinds(requirement)
        .into_iter()
        .find(|m| !provided.contains(m))?;
    let accessor = if missing { "mutating ref" } else { "ref" };
    let descriptor = DESCRIPTORS.iter().find(|d| d.id == "E405")?;
    Some(AnalyzeDiagnostic {
        descriptor_id: descriptor.id,
        severity: descriptor.default_severity,
        message: format!(
            "property '{name}' must lend a reference (`{accessor}`) to satisfy protocol \
             '{proto_name}'"
        ),
        labels: vec![DiagLabel {
            span: decl_span.clone(),
            message: format!("'{name}' has no `{accessor}` accessor"),
            is_primary: true,
        }],
        notes: vec![format!(
            "the requirement lends the place itself; declare `{accessor} {{ … }}` or make \
             '{name}' a stored property"
        )],
    })
}

/// E477 for a property/subscript witness whose read provider is `modifying`.
fn modifying_witness_diag(
    name: &str,
    proto_name: &str,
    span: &kestrel_span::Span,
) -> AnalyzeDiagnostic {
    AnalyzeDiagnostic {
        descriptor_id: DESCRIPTORS[5].id, // E477
        severity: DESCRIPTORS[5].default_severity,
        message: format!(
            "'{name}' satisfies a `{{ get }}` requirement with a `modifying` accessor \
             for protocol '{proto_name}'"
        ),
        labels: vec![DiagLabel {
            span: span.clone(),
            message: format!("'{name}' mutates its receiver when read"),
            is_primary: true,
        }],
        notes: vec![
            "protocol reads borrow `self`; use a plain `get` or `ref` for the witness".into(),
        ],
    }
}

fn signatures_match(proto: Option<&Callable>, imp: Option<&Callable>) -> bool {
    let (Some(proto), Some(imp)) = (proto, imp) else {
        // If either side lacks a Callable component we can't prove a mismatch —
        // keep parity with the previous behavior and treat as matching.
        return true;
    };
    if proto.params.len() != imp.params.len() {
        return false;
    }
    proto
        .params
        .iter()
        .zip(imp.params.iter())
        .all(|(a, b)| a.label == b.label)
}

/// Whether `imp`'s receiver can witness `proto`'s: both static, or both
/// instance with the SAME mode. Exact match (user decision 2026-10-28): the
/// declaration must say what callers get. A borrowing impl of a `consuming`
/// requirement used to be accepted (it "does less"), but readers took the
/// plain `func` for consuming and moved payloads out of `self`, and mono had
/// to adapt every such call with a borrow + destroy.
fn receivers_match(proto: Option<&Callable>, imp: Option<&Callable>) -> bool {
    let (Some(p), Some(i)) = (proto, imp) else {
        return true;
    };
    p.receiver == i.receiver
}

/// The first parameter whose passing convention differs between requirement
/// and witness: `(witness param name, the requirement's mode)`. Exact match
/// (user decision 2026-10-28), like receivers: a `consuming` witness behind a
/// borrowing requirement destroys the caller's still-live value, and a
/// borrowing witness of a `consuming` one leaves mono to adapt every call.
/// Parameter count/labels are `signatures_match`'s job; this zips by position.
fn first_param_convention_mismatch(
    proto: Option<&Callable>,
    imp: Option<&Callable>,
) -> Option<(String, ReceiverKind)> {
    let (Some(p), Some(i)) = (proto, imp) else {
        return None;
    };
    p.params
        .iter()
        .zip(&i.params)
        .find(|(pp, ip)| param_mode(pp) != param_mode(ip))
        .map(|(pp, ip)| (ip.name.clone(), param_mode(pp)))
}

/// A parameter's passing mode, in receiver terms (`is_mut` covers both
/// `mutating` and `consuming`).
fn param_mode(param: &kestrel_ast_builder::AstParam) -> ReceiverKind {
    match (param.is_consuming, param.is_mut) {
        (true, _) => ReceiverKind::Consuming,
        (false, true) => ReceiverKind::Mutating,
        (false, false) => ReceiverKind::Borrowing,
    }
}

fn param_mode_word(kind: &ReceiverKind) -> &'static str {
    match kind {
        ReceiverKind::Borrowing => "a plain (borrowing)",
        ReceiverKind::Mutating => "a `mutating`",
        ReceiverKind::Consuming => "a `consuming`",
    }
}

fn receiver_word(kind: &ReceiverKind) -> &'static str {
    match kind {
        ReceiverKind::Borrowing => "a non-mutating",
        ReceiverKind::Mutating => "a `mutating`",
        ReceiverKind::Consuming => "a `consuming`",
    }
}

/// The name this member answers to. Delegates to name resolution's rule —
/// this was a fork that keyed subscripts on `NodeKind::Subscript` while the
/// real lookup keys them on the `Subscript` marker component.
fn member_lookup_name(cx: &CompilationContext<'_>, entity: Entity) -> Option<String> {
    kestrel_name_res::helpers::member_lookup_name(cx.query, entity).map(str::to_owned)
}

/// Check if an entity has a TypeAlias child with the given name (regardless of binding).
fn has_type_alias_by_name(cx: &CompilationContext<'_>, entity: Entity, name: &str) -> bool {
    !util::children_named_of_kind(cx.query, entity, name, NodeKind::TypeAlias).is_empty()
}

struct ProvidedMembers {
    /// method name → candidate impl entities. A name can map to multiple
    /// overloads that differ by labels/arity; conformance checks must match
    /// each requirement to the overload with the right signature.
    methods: HashMap<String, Vec<Entity>>,
    type_aliases: HashSet<String>,
    /// field name → field entity (for type comparison)
    fields: HashMap<String, Entity>,
}

/// Collect all method names and type alias names provided by a type and its extensions.
fn collect_provided_members(cx: &CompilationContext<'_>, type_entity: Entity) -> ProvidedMembers {
    let mut methods: HashMap<String, Vec<Entity>> = HashMap::new();
    let mut type_aliases = HashSet::new();
    let mut fields = HashMap::new();

    // Direct members
    collect_from_entity(
        cx,
        type_entity,
        &mut methods,
        &mut type_aliases,
        &mut fields,
    );

    // Extension members
    let extensions = cx.query.query(ExtensionsFor {
        target: type_entity,
        root: cx.root,
    });
    for ext in &extensions {
        collect_from_entity(cx, *ext, &mut methods, &mut type_aliases, &mut fields);
    }

    ProvidedMembers {
        methods,
        type_aliases,
        fields,
    }
}

fn collect_from_entity(
    cx: &CompilationContext<'_>,
    entity: Entity,
    methods: &mut HashMap<String, Vec<Entity>>,
    type_aliases: &mut HashSet<String>,
    fields: &mut HashMap<String, Entity>,
) {
    for &child in cx.query.children_of(entity) {
        let name = member_lookup_name(cx, child);
        match cx.query.get::<NodeKind>(child) {
            Some(NodeKind::Function | NodeKind::Subscript | NodeKind::Initializer) => {
                if let Some(name) = name {
                    methods.entry(name).or_default().push(child);
                }
            },
            Some(NodeKind::TypeAlias) => {
                // Only count type aliases with a binding (TypeAnnotation = concrete type)
                if let Some(name) = name
                    && cx.query.get::<TypeAnnotation>(child).is_some()
                {
                    type_aliases.insert(name);
                }
            },
            Some(NodeKind::Field) => {
                if let Some(name) = name {
                    fields.insert(name, child);
                }
            },
            _ => {},
        }
    }
}

/// Variant of `collect_provided_members` for conformance-completeness checks.
///
/// Uses the unified `TypeMembers` query (single source of truth shared with
/// name resolution) to discover every candidate member: direct children,
/// type-extension children, and conformed-protocol-extension children.
///
/// For protocol-extension members, applies `constraint_entailed_by` to drop
/// candidates whose where clauses aren't provable from the conformance
/// context (`decl_entity`'s where clauses + the struct/enum's own).
fn collect_provided_members_for_conformance(
    cx: &CompilationContext<'_>,
    type_entity: Entity,
    decl_entity: Entity,
) -> ProvidedMembers {
    let context_clauses = collect_context_where_clauses(cx, type_entity, decl_entity);
    let candidates = cx.query.query(TypeMembers {
        type_entity,
        root: cx.root,
    });

    let mut methods: HashMap<String, Vec<Entity>> = HashMap::new();
    let mut type_aliases = HashSet::new();
    let mut fields = HashMap::new();

    // Cache protocol→type-param substitutions per protocol so we don't
    // rebuild them for every extension on the same protocol.
    let mut subs_cache: HashMap<Entity, HashMap<Entity, ResolvedTy>> = HashMap::new();

    for member in candidates.iter() {
        if let TypeMemberSource::ProtocolExtension {
            protocol,
            extension,
        } = member.source
        {
            let subs = subs_cache
                .entry(protocol)
                .or_insert_with(|| build_protocol_param_substitution(cx, type_entity, protocol));
            if !extension_clauses_entailed(cx, extension, type_entity, subs, &context_clauses) {
                continue;
            }
        }
        bin_member(
            cx,
            member.entity,
            &mut methods,
            &mut type_aliases,
            &mut fields,
        );
    }

    ProvidedMembers {
        methods,
        type_aliases,
        fields,
    }
}

/// True if every where clause on `extension` (substituted via `proto_subs`
/// from the protocol's type params to the conforming type's bindings) is
/// entailed by `context_clauses`. Empty extension clauses always entail.
fn extension_clauses_entailed(
    cx: &CompilationContext<'_>,
    extension: Entity,
    type_entity: Entity,
    proto_subs: &HashMap<Entity, ResolvedTy>,
    context_clauses: &[ResolvedWhereClause],
) -> bool {
    let ext_clauses = cx.query.query(WhereClausesOf {
        entity: extension,
        root: cx.root,
    });
    // A concrete conformer (a struct or enum, not a protocol's blanket
    // conformance) answers `Self: Q` with a real conformance check: `C: P`
    // gets `extend P where Self: Copyable` exactly when `C` is Copyable.
    let concrete_self = matches!(
        cx.query.get::<NodeKind>(type_entity),
        Some(NodeKind::Struct | NodeKind::Enum)
    )
    .then(|| self_type_for_compare(cx, type_entity));
    // An equality clause on a concrete conformer (`extend Yieldable: Iterator
    // where Return = ()`) is decided by the conformer's actual binding, which
    // param-to-param entailment cannot see: ask the entailment kernel. Only
    // for a non-generic conformer, since the kernel counts an undecided
    // (param-dependent) clause as holding.
    let ground_self = concrete_self.as_ref().filter(|_| {
        cx.query
            .get::<TypeParams>(type_entity)
            .is_none_or(|tp| tp.0.is_empty())
    });
    let concrete_equality_holds = || {
        ground_self
            .map(|self_ty| resolved_extension_bounds_hold(cx.query, extension, self_ty, cx.root))
    };
    ext_clauses.iter().all(|c| {
        if matches!(c, ResolvedWhereClause::Equality { .. })
            && let Some(holds) = concrete_equality_holds()
        {
            return holds;
        }
        if let (
            ResolvedWhereClause::Bound {
                subject: WhereSubject::SelfType,
                protocol,
                ..
            },
            Some(self_ty),
        ) = (c, &concrete_self)
        {
            return resolved_satisfies(cx.query, self_ty, *protocol, cx.root);
        }
        // A bound whose param maps to a CONCRETE type can't be discharged by
        // param-to-param entailment — it needs a real conforms-to check
        // (`Int64: Equatable`). `extend Container[T] where T: Equatable`
        // provides `isEqual` to `BoxC: Container[Int64]` exactly when Int64
        // genuinely satisfies Equatable. This is the constrained-protocol-
        // extension witness the stdlib's own Array/Slice idiom relies on (#213).
        // `as_param()` keeps projection subjects out of this concrete-binding
        // check: `substitute_clause` renames their root, and a concrete root
        // makes it `None` (not entailed), since `Int64.Item: P` needs a real
        // conformance check this path does not do.
        if let ResolvedWhereClause::Bound {
            subject, protocol, ..
        } = c
            && let Some(param) = subject.as_param()
            && let Some(binding) = proto_subs.get(&param)
            && !matches!(binding, ResolvedTy::Param { .. })
        {
            return resolved_satisfies(cx.query, binding, *protocol, cx.root);
        }
        // Param-to-param (or unsubstituted) bound: discharge by entailment from
        // the conformance context's own where clauses.
        let Some(substituted) = substitute_clause(c, proto_subs) else {
            return false;
        };
        constraint_entailed_by(cx.query, cx.root, &substituted, context_clauses)
    })
}

/// Apply `proto_subs` (protocol-param → conforming-type binding) to a where
/// clause: its subject (root param, through any projection) and, for an
/// equality, every `Param` inside the RHS. Returns `None` if any referenced
/// param maps to a non-`Param` binding (concrete type), since the entailment
/// check only handles param-to-param.
fn substitute_clause(
    clause: &ResolvedWhereClause,
    proto_subs: &HashMap<Entity, ResolvedTy>,
) -> Option<ResolvedWhereClause> {
    match clause {
        ResolvedWhereClause::Bound {
            subject,
            protocol,
            protocol_type_args,
        } => Some(ResolvedWhereClause::Bound {
            subject: substitute_subject(subject, proto_subs)?,
            protocol: *protocol,
            protocol_type_args: protocol_type_args.clone(),
        }),
        ResolvedWhereClause::Equality { subject, rhs } => Some(ResolvedWhereClause::Equality {
            subject: substitute_subject(subject, proto_subs)?,
            rhs: rhs.try_rename_params(&mut |p| rename_param(p, proto_subs))?,
        }),
        ResolvedWhereClause::NotBound { subject, protocol } => {
            Some(ResolvedWhereClause::NotBound {
                subject: substitute_subject(subject, proto_subs)?,
                protocol: *protocol,
            })
        },
    }
}

/// Rename a where-clause subject's root param through `proto_subs`, keeping
/// every projection above it (`T.Item` → `U.Item`). `Self` has no param to
/// rename and is kept as written.
fn substitute_subject(
    subject: &WhereSubject,
    proto_subs: &HashMap<Entity, ResolvedTy>,
) -> Option<WhereSubject> {
    Some(match subject {
        WhereSubject::Param(p) => WhereSubject::Param(rename_param(*p, proto_subs)?),
        WhereSubject::SelfType => WhereSubject::SelfType,
        WhereSubject::Projection { base, assoc } => WhereSubject::Projection {
            base: Box::new(substitute_subject(base, proto_subs)?),
            assoc: *assoc,
        },
    })
}

/// One param through `proto_subs`: unmapped stays itself, a param binding
/// renames, a concrete binding is `None` (param-to-param entailment cannot
/// judge it).
fn rename_param(param: Entity, proto_subs: &HashMap<Entity, ResolvedTy>) -> Option<Entity> {
    match proto_subs.get(&param) {
        Some(ResolvedTy::Param { entity }) => Some(*entity),
        Some(_) => None,
        None => Some(param),
    }
}

/// Build a map: protocol's type param entity → the conforming type's binding,
/// from the conformance declaration's AST type (e.g. `Slice[T]` in
/// `struct Array[T]: Slice[T]` binds `Slice`'s `T` to `Array`'s `T`).
/// Empty if the protocol has no type params or no conformance is found.
fn build_protocol_param_substitution(
    cx: &CompilationContext<'_>,
    type_entity: Entity,
    proto: Entity,
) -> HashMap<Entity, ResolvedTy> {
    let proto_params = cx
        .query
        .get::<TypeParams>(proto)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    if proto_params.is_empty() {
        return HashMap::new();
    }
    let Some((conformance_ast, conformance_decl)) =
        find_conformance_declaration(cx, type_entity, proto)
    else {
        return HashMap::new();
    };
    let subs = build_proto_param_subs(cx, type_entity, proto, &conformance_ast, conformance_decl);
    subs.into_iter().collect()
}

/// Find the AstType + decl entity that declares `type_entity`'s conformance
/// to `target_proto`. Looks at the type itself first, then any extensions on
/// it that add conformances.
fn find_conformance_declaration(
    cx: &CompilationContext<'_>,
    type_entity: Entity,
    target_proto: Entity,
) -> Option<(AstType, Entity)> {
    let mut search = vec![type_entity];
    let extensions = cx.query.query(ExtensionsFor {
        target: type_entity,
        root: cx.root,
    });
    search.extend(extensions);
    for &decl in &search {
        let Some(conformances) = cx.query.get::<Conformances>(decl) else {
            continue;
        };
        for item in &conformances.0 {
            let ConformanceItem::Positive(ast_ty, ..) = item else {
                continue;
            };
            if resolve_conformance(cx, ast_ty, decl) == Some(target_proto) {
                return Some((ast_ty.clone(), decl));
            }
        }
    }
    None
}

/// Bin a single discovered member into the appropriate `ProvidedMembers`
/// bucket by `NodeKind`. Mirrors the per-child logic in `collect_from_entity`.
fn bin_member(
    cx: &CompilationContext<'_>,
    entity: Entity,
    methods: &mut HashMap<String, Vec<Entity>>,
    type_aliases: &mut HashSet<String>,
    fields: &mut HashMap<String, Entity>,
) {
    let name = member_lookup_name(cx, entity);
    match cx.query.get::<NodeKind>(entity) {
        Some(NodeKind::Function | NodeKind::Subscript | NodeKind::Initializer) => {
            if let Some(name) = name {
                methods.entry(name).or_default().push(entity);
            }
        },
        Some(NodeKind::TypeAlias) => {
            // Only count type aliases with a binding (concrete RHS).
            if let Some(name) = name
                && cx.query.get::<TypeAnnotation>(entity).is_some()
            {
                type_aliases.insert(name);
            }
        },
        Some(NodeKind::Field) => {
            if let Some(name) = name {
                fields.insert(name, entity);
            }
        },
        _ => {},
    }
}

/// Where clauses considered in scope for a conformance check: those on the
/// conformance decl plus those on the struct/enum itself. Clause params are
/// normalized to the struct's type-param entities — the conformance decl
/// (e.g. `extend Array[T]: Equatable where T: Equatable`) declares its own
/// `T` distinct from the struct's `T`, so we map decl's params positionally
/// onto the struct's params before returning.
fn collect_context_where_clauses(
    cx: &CompilationContext<'_>,
    type_entity: Entity,
    decl_entity: Entity,
) -> Vec<ResolvedWhereClause> {
    let mut clauses = cx.query.query(WhereClausesOf {
        entity: decl_entity,
        root: cx.root,
    });
    if decl_entity != type_entity {
        // Normalize decl's type params → struct's type params positionally.
        let decl_params: Vec<Entity> = cx
            .query
            .get::<TypeParams>(decl_entity)
            .map(|tp| tp.0.clone())
            .unwrap_or_default();
        let struct_params: Vec<Entity> = cx
            .query
            .get::<TypeParams>(type_entity)
            .map(|tp| tp.0.clone())
            .unwrap_or_default();
        let decl_to_struct: HashMap<Entity, Entity> = decl_params
            .iter()
            .zip(struct_params.iter())
            .map(|(&d, &s)| (d, s))
            .collect();
        // Remap ONLY a bare `Param` root. A projection subject is left
        // untouched — that is what happened when it was a separate clause
        // variant this `if let` never matched.
        // TODO(G17 stage 3a): remapping a projection's base is the desirable
        // behaviour, but it is a semantic change and belongs in its own commit.
        for clause in &mut clauses {
            if let ResolvedWhereClause::Bound { subject, .. } = clause
                && let WhereSubject::Param(param) = subject
                && let Some(&mapped) = decl_to_struct.get(param)
            {
                *param = mapped;
            }
        }

        let from_struct = cx.query.query(WhereClausesOf {
            entity: type_entity,
            root: cx.root,
        });
        clauses.extend(from_struct);
    }
    clauses
}

/// Resolve a conformance AstType to a protocol entity.
fn resolve_conformance(
    cx: &CompilationContext<'_>,
    ast_ty: &kestrel_ast::AstType,
    context_entity: Entity,
) -> Option<Entity> {
    let kestrel_ast::AstType::Named { segments, .. } = ast_ty else {
        return None;
    };
    let seg_names: Vec<String> = segments.iter().map(|s| s.name.clone()).collect();
    let context = cx.query.parent_of(context_entity).unwrap_or(cx.root);
    match cx.query.query(ResolveTypePath {
        segments: seg_names,
        context,
        root: cx.root,
    }) {
        TypeResolution::Found(entity) => Some(entity),
        _ => None,
    }
}

/// Compare each param type of proto_method and impl_method under a conformance
/// env that maps `Self` to the concrete type. Returns true iff all params
/// match (or at least don't disagree). Used to distinguish sibling protocol
/// methods that share a name + labels but differ in parameter types.
fn param_types_match(
    cx: &CompilationContext<'_>,
    type_entity: Entity,
    protocol: Entity,
    proto_method: Entity,
    impl_method: Entity,
) -> bool {
    let proto_params = cx.query.query(LowerCallableTypes {
        entity: proto_method,
        root: cx.root,
    });
    let impl_params = cx.query.query(LowerCallableTypes {
        entity: impl_method,
        root: cx.root,
    });
    let (Some(proto_params), Some(impl_params)) = (proto_params, impl_params) else {
        return true;
    };
    if proto_params.len() != impl_params.len() {
        return false;
    }
    let mut env = type_compare_env_for_conformance(cx, type_entity, protocol, None);
    let proto_ty_params: Vec<Entity> = cx
        .query
        .get::<TypeParams>(proto_method)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    let impl_ty_params: Vec<Entity> = cx
        .query
        .get::<TypeParams>(impl_method)
        .map(|tp| tp.0.clone())
        .unwrap_or_default();
    for (&p, &i) in proto_ty_params.iter().zip(impl_ty_params.iter()) {
        env.param_subs.push((p, ResolvedTy::Param { entity: i }));
    }
    for (proto_ty, impl_ty) in proto_params.iter().zip(impl_params.iter()) {
        let (Some(proto_ty), Some(impl_ty)) = (proto_ty, impl_ty) else {
            continue;
        };
        if !compare_hir_types(cx.query, proto_ty, impl_ty, &env).is_equal_or_unknown() {
            return false;
        }
    }
    true
}

/// True iff there exists a pair (a, b) in `protocols` where neither `a`
/// transitively conforms to `b` nor vice versa. If all pairs are related via
/// refinement/extension, a single impl method covers them all — no ambiguity.
fn has_unrelated_pair(cx: &CompilationContext<'_>, protocols: &[Entity]) -> bool {
    if protocols.len() < 2 {
        return false;
    }
    let closures: Vec<Vec<Entity>> = protocols
        .iter()
        .map(|&p| {
            cx.query.query(ConformingProtocols {
                entity: p,
                root: cx.root,
            })
        })
        .collect();
    for i in 0..protocols.len() {
        for j in (i + 1)..protocols.len() {
            let a = protocols[i];
            let b = protocols[j];
            let a_refines_b = closures[i].contains(&b);
            let b_refines_a = closures[j].contains(&a);
            if !a_refines_b && !b_refines_a {
                return true;
            }
        }
    }
    false
}

/// Check 9 (E463): An impl method that exactly satisfies the signature of
/// method requirements from two or more DIFFERENT conformed protocols is
/// ambiguous — the user must disambiguate (typically by extending each
/// protocol with a qualified impl). Inherited declarations don't count as a
/// second source, so we only walk each protocol's *direct* children.
fn check_ambiguous_method_satisfaction(
    cx: &CompilationContext<'_>,
    type_entity: Entity,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let provided = collect_provided_members(cx, type_entity);
    let conforming = cx.query.query(ConformingProtocols {
        entity: type_entity,
        root: cx.root,
    });
    if conforming.len() < 2 {
        return;
    }

    for (method_name, impl_candidates) in &provided.methods {
        for &impl_method in impl_candidates {
            if cx.query.get::<NodeKind>(impl_method) != Some(&NodeKind::Function) {
                continue;
            }
            let impl_call = cx.query.get::<Callable>(impl_method);

            // Walk direct children of each conformed protocol — a method
            // inherited from a parent protocol won't appear as a child of
            // the refining protocol, so this naturally counts each distinct
            // declaration exactly once.
            let mut matching_protocols: Vec<Entity> = Vec::new();
            for &proto in &conforming {
                for child in util::children_of_kind(cx.query, proto, NodeKind::Function) {
                    let Some(child_name) = member_lookup_name(cx, child) else {
                        continue;
                    };
                    if &child_name != method_name {
                        continue;
                    }
                    let proto_call = cx.query.get::<Callable>(child);
                    if signatures_match(proto_call, impl_call)
                        && receivers_match(proto_call, impl_call)
                        && first_param_convention_mismatch(proto_call, impl_call).is_none()
                        && param_types_match(cx, type_entity, proto, child, impl_method)
                        // A different return type is a different requirement:
                        // `iter() -> Int64` (Walk) never satisfies Iterable's
                        // `iter() -> TargetIterator`.
                        && method_return_type_matches(
                            cx,
                            child,
                            impl_method,
                            type_entity,
                            proto,
                            &[],
                            None,
                        )
                    {
                        matching_protocols.push(proto);
                    }
                }
            }

            matching_protocols.sort_unstable_by_key(|e| e.index());
            matching_protocols.dedup();

            // If every pair of matching protocols is related via refinement
            // or extension (i.e. one conforms to the other), then the impl
            // method satisfies them through a single chain — not ambiguous.
            // Example: `extend Equatable: Equal[Self]` makes Equatable types
            // auto-conform to Equal, so a struct's `equals` serves both.
            if matching_protocols.len() >= 2 && !has_unrelated_pair(cx, &matching_protocols) {
                continue;
            }

            if matching_protocols.len() >= 2 {
                let names: Vec<String> = matching_protocols
                    .iter()
                    .map(|&p| util::entity_name(cx.query, p))
                    .collect();
                let span = util::entity_span(cx.query, impl_method);
                diags.push(AnalyzeDiagnostic {
                    descriptor_id: "E463",
                    severity: Severity::Error,
                    message: format!(
                        "method '{}' is ambiguous: satisfies requirements of multiple protocols ({})",
                        method_name,
                        names.join(", ")
                    ),
                    labels: vec![DiagLabel {
                        span,
                        message: "ambiguous protocol method".into(),
                        is_primary: true,
                    }],
                    notes: vec![
                        "provide distinct implementations via `extend Type: Protocol { ... }` for each protocol".into(),
                    ],
                });
            }
        }
    }
}

fn descriptor(id: &str) -> &'static DiagnosticDescriptor {
    DESCRIPTORS
        .iter()
        .find(|d| d.id == id)
        .expect("conformance_completeness descriptor")
}

/// E644 / E645: an unsafe protocol's conformance must say `unsafe P`, and a
/// safe protocol's should not.
fn check_conformance_unsafety(
    cx: &CompilationContext<'_>,
    item: &ConformanceItem,
    protocol: Entity,
    decl: Entity,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let ConformanceItem::Positive(_, syntax, written_unsafe) = item else {
        return;
    };
    let needs_unsafe = is_unsafe_protocol(cx.query, protocol);
    if needs_unsafe == *written_unsafe {
        return;
    }
    let proto = util::entity_name(cx.query, protocol);
    let (d, message, label) = if needs_unsafe {
        (
            descriptor("E644"),
            format!("'{proto}' is an unsafe protocol; write the conformance as `unsafe {proto}`"),
            "conformance to an unsafe protocol",
        )
    } else {
        (
            descriptor("E645"),
            format!("'{proto}' is not an unsafe protocol; `unsafe` here has no effect"),
            "unnecessary `unsafe`",
        )
    };
    let decl_span = util::entity_span(cx.query, decl);
    let range = syntax.text_range();
    let span = kestrel_span::Span::new(
        decl_span.file_id,
        usize::from(range.start())..usize::from(range.end()),
    );
    diags.push(AnalyzeDiagnostic {
        descriptor_id: d.id,
        severity: d.default_severity,
        message,
        labels: vec![DiagLabel {
            span,
            message: label.into(),
            is_primary: true,
        }],
        notes: vec![],
    });
}

/// E643: a witness may not need `unsafe` when its requirement doesn't —
/// generic code reaches the witness through the safe requirement.
fn check_witness_unsafety(
    cx: &CompilationContext<'_>,
    requirement: Entity,
    witness: Entity,
    name: &str,
    proto_name: &str,
    diags: &mut Vec<AnalyzeDiagnostic>,
) {
    let unsafe_of = |entity| cx.query.query(UnsafetyOf { entity }).is_some();
    if !unsafe_of(witness) || unsafe_of(requirement) {
        return;
    }
    let d = descriptor("E643");
    diags.push(AnalyzeDiagnostic {
        descriptor_id: d.id,
        severity: d.default_severity,
        message: format!(
            "'{name}' is unsafe, but the requirement it satisfies in protocol '{proto_name}' is not"
        ),
        labels: vec![
            DiagLabel {
                span: util::entity_span(cx.query, witness),
                message: "unsafe witness".into(),
                is_primary: true,
            },
            DiagLabel {
                span: util::entity_span(cx.query, requirement),
                message: "safe requirement".into(),
                is_primary: false,
            },
        ],
        notes: vec!["mark the requirement `unsafe`, or make the witness safe".into()],
    });
}
