//! Who implements a protocol, or one of its requirements.

use kestrel_ast_builder::{Callable, Name, NodeKind};
use kestrel_hecs::{Entity, World};
use kestrel_name_res::{ConformingProtocols, ExtensionsFor, TypeMembers};
use kestrel_semantics::{ProtocolRefines, ResolvedConformances};

/// The declarations that implement `entity`, in no particular order.
///
/// - Of a protocol: whatever says a type conforms to it, which is the type's
///   declaration or an `extend`.
/// - Of a protocol's requirement: the member that satisfies it in each
///   conforming type, and the defaults in protocol extensions.
/// - Of a struct or enum: its extensions.
pub fn implementations(world: &World, root: Entity, entity: Entity) -> Vec<Entity> {
    match world.get::<NodeKind>(entity) {
        Some(NodeKind::Protocol) => conformers(world, root, entity)
            .into_iter()
            .map(|ty| conformance_site(world, root, ty, entity))
            .collect(),
        Some(NodeKind::Struct | NodeKind::Enum) => extensions(world, root, entity),
        _ => {
            let is_protocol = |p: &Entity| world.get::<NodeKind>(*p) == Some(&NodeKind::Protocol);
            let protocol = world.parent_of(entity).filter(is_protocol);
            protocol.map_or_else(Vec::new, |p| witnesses(world, root, p, entity))
        },
    }
}

fn extensions(world: &World, root: Entity, target: Entity) -> Vec<Entity> {
    world.query_context().query(ExtensionsFor { target, root })
}

/// Every struct and enum that conforms to `protocol`.
fn conformers(world: &World, root: Entity, protocol: Entity) -> Vec<Entity> {
    let ctx = world.query_context();
    world
        .iter_component::<NodeKind>()
        .filter(|(_, kind)| matches!(kind, NodeKind::Struct | NodeKind::Enum))
        .map(|(entity, _)| entity)
        .filter(|&entity| {
            let protocols = ctx.query(ConformingProtocols { entity, root });
            protocols.contains(&protocol)
        })
        .collect()
}

/// The declaration that makes `ty` conform to `protocol`: the one naming it,
/// or a protocol that refines it.
fn conformance_site(world: &World, root: Entity, ty: Entity, protocol: Entity) -> Entity {
    let ctx = world.query_context();
    let names_it = |&declaration: &Entity| {
        let conformances = ctx.query(ResolvedConformances {
            entity: declaration,
            root,
        });
        conformances.positives().any(|item| {
            item.protocol().is_some_and(|named| {
                ctx.query(ProtocolRefines {
                    protocol: named,
                    base: protocol,
                    root,
                })
            })
        })
    };
    let mut declarations = std::iter::once(ty).chain(extensions(world, root, ty));
    declarations.find(names_it).unwrap_or(ty)
}

/// The members that satisfy `requirement`, matched as conformance matches
/// them: by kind, name and argument labels.
fn witnesses(world: &World, root: Entity, protocol: Entity, requirement: Entity) -> Vec<Entity> {
    let ctx = world.query_context();
    let key = |entity: Entity| {
        let labels = world.get::<Callable>(entity).map(|callable| {
            let labels = callable.params.iter().map(|p| p.label.clone());
            labels.collect::<Vec<_>>()
        });
        (
            world.get::<NodeKind>(entity),
            world.get::<Name>(entity).map(|n| &n.0),
            labels,
        )
    };
    let wanted = key(requirement);
    // A default is a member of every type that doesn't override it, so it
    // comes up many times.
    let mut found: Vec<Entity> = conformers(world, root, protocol)
        .into_iter()
        .flat_map(|type_entity| {
            let members = ctx.query(TypeMembers { type_entity, root });
            members.iter().map(|m| m.entity).collect::<Vec<_>>()
        })
        .filter(|&member| key(member) == wanted)
        .collect();
    found.sort_by_key(|e| e.index());
    found.dedup();
    found
}

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_ast_builder::DeclSpan;
    use kestrel_compiler::Compiler;

    const SOURCE: &str = "module T
protocol Shape { func area() -> lang.i64; func scaled(by n: lang.i64) -> Self }
protocol Solid: Shape {}
struct Square: Shape {
    func area() -> lang.i64 { 1 }
    func area(of x: lang.i64) -> lang.i64 { x }
}
enum Dot {}
extend Dot: Solid { func area() -> lang.i64 { 0 } }
struct Other { func area() -> lang.i64 { 2 } }
";

    /// The first line of each implementation of the declaration at `at`.
    fn found(at: &str) -> Vec<&'static str> {
        let mut c = Compiler::new();
        let file = c.set_source("/tmp/implementations.ks", SOURCE.into());
        c.build(file);
        let start = |e: Entity| c.world().get::<DeclSpan>(e).map(|s| s.0.start);
        let offset = SOURCE.find(at).expect("in the source");
        let (entity, _) = c
            .world()
            .iter_component::<NodeKind>()
            .find(|(e, _)| start(*e) == Some(offset))
            .expect("a declaration");
        let mut sites: Vec<usize> = implementations(c.world(), c.root(), entity)
            .into_iter()
            .filter_map(start)
            .collect();
        sites.sort_unstable();
        let line = |at: usize| SOURCE[at..].lines().next().expect("a line");
        sites.into_iter().map(line).collect()
    }

    #[test]
    fn of_a_protocol_where_each_type_says_so() {
        assert_eq!(
            found("protocol Shape"),
            [
                "struct Square: Shape {",
                "extend Dot: Solid { func area() -> lang.i64 { 0 } }"
            ]
        );
    }

    #[test]
    fn of_a_requirement_the_members_with_its_labels() {
        assert_eq!(
            found("func area() -> lang.i64;"),
            [
                "func area() -> lang.i64 { 1 }",
                "func area() -> lang.i64 { 0 } }"
            ]
        );
    }

    #[test]
    fn of_a_type_its_extensions() {
        assert_eq!(found("enum Dot").len(), 1);
        assert!(found("struct Other").is_empty());
    }
}
