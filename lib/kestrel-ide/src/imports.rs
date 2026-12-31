//! Bringing a declaration into scope: which modules offer a name, and the
//! edit that imports it.

use kestrel_ast_builder::attrs::is_doc_hidden;
use kestrel_ast_builder::{Name, NodeKind, Typed};
use kestrel_hecs::{Entity, World};
use kestrel_name_res::{IsVisibleFrom, NameResolution, ResolveName};
use kestrel_syntax_tree::ast::{self, AstNode};
use kestrel_syntax_tree::{SyntaxKind as K, SyntaxNode};

use crate::fixes::Edit;
use crate::names::FileNames;

/// A declaration that `context` could import but has not.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Importable {
    pub entity: Entity,
    pub name: String,
    /// The module to import it from, dotted.
    pub module: String,
}

/// Every module-level declaration whose name `wanted` accepts, that `context`
/// may see and that its name does not already find there. Sorted, so the
/// answer doesn't depend on load order.
pub fn importable(
    world: &World,
    root: Entity,
    context: Entity,
    wanted: impl Fn(&str) -> bool,
) -> Vec<Importable> {
    let ctx = world.query_context();
    let mut found: Vec<Importable> = world
        .iter_component::<Name>()
        .filter(|(_, name)| !name.0.starts_with('_') && wanted(&name.0))
        .filter(|(e, _)| is_importable_kind(world, *e))
        .filter_map(|(entity, name)| {
            let module = module_path(world, root, world.parent_of(entity)?)?;
            Some(Importable {
                entity,
                name: name.0.clone(),
                module,
            })
        })
        .filter(|i| {
            let target = i.entity;
            ctx.query(IsVisibleFrom { target, context }) && !is_doc_hidden(&ctx, target)
        })
        .filter(|i| {
            let name = i.name.clone();
            let known = ctx.query(ResolveName {
                name,
                context,
                root,
            });
            matches!(known, NameResolution::NotFound)
        })
        .collect();
    found.sort_by(|a, b| (&a.name, &a.module).cmp(&(&b.name, &b.module)));
    // Overloads and `@platform` variants are one name to import.
    found.dedup_by(|a, b| a.name == b.name && a.module == b.module);
    found
}

/// Whether a declaration may be used where a type is required.
pub fn is_type(world: &World, entity: Entity) -> bool {
    world.has::<Typed>(entity)
}

fn is_importable_kind(world: &World, entity: Entity) -> bool {
    matches!(
        world.get::<NodeKind>(entity),
        Some(
            NodeKind::Struct
                | NodeKind::Enum
                | NodeKind::Protocol
                | NodeKind::TypeAlias
                | NodeKind::Function
                | NodeKind::Field
        )
    )
}

/// `std.collections` for that module; `None` for anything that is not one.
fn module_path(world: &World, root: Entity, module: Entity) -> Option<String> {
    let mut segments = Vec::new();
    let mut current = module;
    while current != root {
        if world.get::<NodeKind>(current) != Some(&NodeKind::Module) {
            return None;
        }
        segments.push(world.get::<Name>(current)?.0.clone());
        current = world.parent_of(current)?;
    }
    segments.reverse();
    (!segments.is_empty()).then(|| segments.join("."))
}

/// The edit that imports `item` into `file`: one more name in an
/// `import module.(…)` that is already there, else a new line.
pub fn import_edit(names: &FileNames<'_>, item: &Importable) -> Option<Edit> {
    let file = names.file();
    let syntax = names.syntax();
    let imports: Vec<_> = syntax
        .children()
        .filter_map(ast::ImportDeclaration::cast)
        .collect();

    let extended = imports.iter().find_map(|import| {
        let path = import
            .syntax()
            .children()
            .find(|n| n.kind() == K::ModulePath)?;
        if path.text().to_string().trim() != item.module {
            return None;
        }
        descendants(import.syntax(), K::ImportItem).last()
    });
    if let Some(last) = extended {
        let at = usize::from(last.text_range().end());
        return Some(Edit::insert(file, at, format!(", {}", item.name)));
    }

    let line = format!("import {}.({})", item.module, item.name);
    if let Some(last) = imports.last() {
        let at = usize::from(last.syntax().text_range().end());
        return Some(Edit::insert(file, at, format!("\n{line}")));
    }
    let module = syntax
        .children()
        .find(|n| n.kind() == K::ModuleDeclaration)?;
    let at = usize::from(module.text_range().end());
    Some(Edit::insert(file, at, format!("\n\n{line}")))
}

fn descendants(node: &SyntaxNode, kind: K) -> impl Iterator<Item = SyntaxNode> {
    node.descendants().filter(move |n| n.kind() == kind)
}
