//! `textDocument/hover` — what the thing under the cursor is.
//!
//! - A name of a declaration: its attributes and signature as written, its
//!   deprecation, its doc comment, and links to the types involved.
//! - A local: `let name: Type`.
//! - An attribute: what it does, from the compiler's attribute registry.
//! - Any other expression: its inferred type.
//!
//! What a name refers to is [`FileNames`]'s answer, shared with definition
//! and references. A signature is the source from the declaration's start to
//! its body, so it shows a type's header and conformances, not its members.

use kestrel_ast_builder::attrs::{UseRestrictionOf, registry};
use kestrel_ast_builder::{DeclSpan, Documentation, Name, NodeKind};
use kestrel_hecs::{Entity, World};
use kestrel_hir::res::LocalId;
use kestrel_syntax_tree::{SyntaxKind, SyntaxNode, SyntaxToken};
use kestrel_type_infer::InferBody;
use kestrel_type_infer::result::ResolvedTy;
use rowan::TextRange;
use tower_lsp_server::ls_types::{Hover, HoverContents, HoverParams, MarkupContent, MarkupKind};

use crate::names::{FileNames, Role};
use crate::request::{DocumentCx, in_document};
use crate::semantic::{self, Target};
use crate::server::SharedState;
use crate::sources::Sources;
use crate::ty_format::{format_ty, named_entities};

pub async fn handle(state: SharedState, params: HoverParams) -> Option<Hover> {
    let uri = params.text_document_position_params.text_document.uri;
    let pos = params.text_document_position_params.position;

    in_document(&state, &uri, move |cx| {
        let DocumentCx {
            world,
            root,
            sources,
            line_index,
            file,
            ..
        } = cx;
        let (value, range) = hover_at(world, root, sources, file, cx.offset(pos))?;
        Some(Hover {
            contents: HoverContents::Markup(MarkupContent {
                kind: MarkupKind::Markdown,
                value,
            }),
            range: Some(line_index.range_for(range.start().into(), range.end().into())),
        })
    })
    .await
}

/// The hover text at `offset`, and the source it describes: the name under
/// the cursor, never the declaration or expression around it.
fn hover_at(
    world: &World,
    root: Entity,
    sources: &Sources,
    file: Entity,
    offset: usize,
) -> Option<(String, TextRange)> {
    let names = FileNames::new(world, root, file)?;
    let token = names.token_at(offset)?;
    let inferred = inferred_type(world, root, file, offset);
    let md = match names.target_at(offset) {
        Some(Target::Entity(entity)) => {
            let mut md = render_entity(world, sources, entity)?;
            append_container(&mut md, world, sources, entity);
            if let Some((ty, _)) = &inferred {
                append_type_links(&mut md, world, sources, ty);
            }
            md
        },
        Some(Target::Local { body, id }) => local_hover(world, root, sources, body, id)?,
        None if names.role(&token) == Role::Attribute => attribute_hover(&token)?,
        None if token.kind() == SyntaxKind::Identifier => return None,
        None => {
            let (ty, range) = inferred?;
            let mut md = format!("```kestrel\n{}\n```", format_ty(world, root, &ty));
            append_type_links(&mut md, world, sources, &ty);
            return Some((md, range));
        },
    };
    Some((md, token.text_range()))
}

/// The type inferred for the innermost expression at `offset`, with the
/// expression's extent.
pub(crate) fn inferred_type(
    world: &World,
    root: Entity,
    file: Entity,
    offset: usize,
) -> Option<(ResolvedTy, TextRange)> {
    let body = semantic::body_entity_at(world, file, offset)?;
    let lowered = semantic::lowered_body(world, root, body)?;
    let expr = semantic::expr_at(world, body, &lowered, offset)?;
    let typed = world
        .query_context()
        .query(InferBody { entity: body, root })?;
    let span = semantic::hir_expr_span(&lowered.body.exprs[expr]);
    let range = TextRange::new((span.start as u32).into(), (span.end as u32).into());
    Some((typed.expr_types.get(&expr)?.clone(), range))
}

/// `let total: Int64`, for a local, a parameter or a pattern binding.
fn local_hover(
    world: &World,
    root: Entity,
    sources: &Sources,
    body: Entity,
    id: LocalId,
) -> Option<String> {
    let lowered = semantic::lowered_body(world, root, body)?;
    let typed = world
        .query_context()
        .query(InferBody { entity: body, root })?;
    let ty = typed.local_types.get(&id)?;
    let local = &lowered.body.locals[id];
    let keyword = if local.is_mut { "var" } else { "let" };
    let mut md = format!(
        "```kestrel\n{keyword} {}: {}\n```",
        local.name,
        format_ty(world, root, ty)
    );
    append_type_links(&mut md, world, sources, ty);
    Some(md)
}

/// What an attribute does, from the registry the compiler checks it against.
fn attribute_hover(name: &SyntaxToken) -> Option<String> {
    let def = registry::lookup(name.text())?;
    Some(format!("```kestrel\n@{}\n```\n\n{}", def.name, def.doc))
}

/// "Defined in `Point`", for a member of a type.
fn append_container(md: &mut String, world: &World, sources: &Sources, entity: Entity) {
    let container = world.parent_of(entity).filter(|p| {
        world
            .get::<NodeKind>(*p)
            .is_some_and(NodeKind::is_type_scope)
    });
    if let Some(container) = container
        && let Some(link) = entity_link(world, sources, container)
    {
        let name = world.get::<Name>(container).map_or("?", |n| n.0.as_str());
        md.push_str(&format!("\n\nDefined in [{name}]({link})"));
    }
}

/// The markdown for a declaration: a code block with its attributes and
/// signature, then its deprecation, then its doc comment.
fn render_entity(world: &World, sources: &Sources, entity: Entity) -> Option<String> {
    let kind = world.get::<NodeKind>(entity)?;
    if !is_renderable(kind) {
        return None;
    }
    let cst = kestrel_ast_builder::syntax::cst_node(world, entity)?;
    let decl_span = world.get::<DeclSpan>(entity)?.0.clone();
    let source = sources.get(&semantic::entity_file_path(world, entity)?)?;

    let mut code: Vec<String> = written_attributes(&cst);
    let signature = signature_text(source.text(), &cst, &decl_span);
    code.push(signature.trim().to_string());
    let mut md = format!("```kestrel\n{}\n```", code.join("\n"));

    let restriction = world.query_context().query(UseRestrictionOf { entity });
    if let Some(restriction) = restriction {
        let name = world.get::<Name>(entity).map_or("this", |n| n.0.as_str());
        let text = restriction.describe(&format!("`{name}`"));
        md.push_str(&format!("\n\n**{text}**"));
    }
    if let Some(docs) = world
        .get::<Documentation>(entity)
        .filter(|d| !d.0.is_empty())
    {
        md.push_str(&format!("\n\n{}", docs.0));
    }
    Some(md)
}

/// The attributes on a declaration as written, one per line, without the
/// comments the parser keeps with them.
fn written_attributes(cst: &SyntaxNode) -> Vec<String> {
    let list = cst
        .children()
        .find(|n| n.kind() == SyntaxKind::AttributeList);
    list.iter()
        .flat_map(|l| l.children())
        .filter(|n| n.kind() == SyntaxKind::Attribute)
        .map(|attribute| {
            let tokens = attribute
                .descendants_with_tokens()
                .filter_map(|e| e.into_token())
                .skip_while(|t| t.kind().is_trivia());
            let text: String = tokens.map(|t| t.text().to_string()).collect();
            text.trim_end().to_string()
        })
        .collect()
}

fn is_renderable(kind: &NodeKind) -> bool {
    matches!(
        kind,
        NodeKind::Function
            | NodeKind::Initializer
            | NodeKind::Setter
            | NodeKind::RefAccessor
            | NodeKind::Subscript
            | NodeKind::Field
            | NodeKind::Struct
            | NodeKind::Enum
            | NodeKind::EnumCase
            | NodeKind::Protocol
            | NodeKind::Extension
            | NodeKind::TypeAlias
            | NodeKind::TypeParameter
    )
}

/// Slice the source from the declaration's start to the start of its body
/// block (or to the end of the decl span when there is no body, e.g.
/// stored fields, type aliases). Trims trailing semicolons / whitespace
/// for a clean header.
fn signature_text(source: &str, cst: &SyntaxNode, decl_span: &kestrel_span::Span) -> String {
    let body_start = first_body_block_offset(cst).unwrap_or(decl_span.end);
    let end = body_start.min(decl_span.end);
    let raw = source.get(decl_span.start..end).unwrap_or("");
    raw.trim_end_matches([';', ' ', '\t', '\n', '\r'])
        .to_string()
}

/// Find the byte offset where the declaration's body block (or computed
/// property accessors) begins, if any.
fn first_body_block_offset(cst: &SyntaxNode) -> Option<usize> {
    for child in cst.children() {
        if matches!(
            child.kind(),
            SyntaxKind::FunctionBody
                | SyntaxKind::StructBody
                | SyntaxKind::EnumBody
                | SyntaxKind::ProtocolBody
                | SyntaxKind::ExtensionBody
                | SyntaxKind::SubscriptBody
                | SyntaxKind::PropertyAccessors
                | SyntaxKind::CodeBlock
        ) {
            return Some(child.text_range().start().into());
        }
    }
    None
}

/// Build a `file://` URL pointing at an entity's declaration site.
/// Returns `None` for intrinsic entities with no `FilePath` (e.g. `lang.i64`).
fn entity_link(world: &World, sources: &Sources, entity: Entity) -> Option<String> {
    let path = crate::semantic::entity_file_path(world, entity)?;
    let span = world.get::<DeclSpan>(entity)?.0.clone();
    let pos = sources.get(&path)?.offset_to_position(span.start);
    Some(format!("file://{path}#L{}", pos.line + 1))
}

/// `(declaration, name, link)` for every type `ty` mentions.
fn collect_type_links(
    world: &World,
    sources: &Sources,
    ty: &ResolvedTy,
    out: &mut Vec<(Entity, String, String)>,
) {
    out.extend(named_entities(ty).into_iter().filter_map(|entity| {
        let name = world.get::<Name>(entity)?.0.clone();
        Some((entity, name, entity_link(world, sources, entity)?))
    }));
}

/// Append `[Name1](link) | [Name2](link)`, for the types `ty` mentions.
fn append_type_links(md: &mut String, world: &World, sources: &Sources, ty: &ResolvedTy) {
    let mut links = Vec::new();
    collect_type_links(world, sources, ty, &mut links);
    if links.is_empty() {
        return;
    }
    let links: Vec<String> = links
        .into_iter()
        .map(|(_, name, url)| format!("[{name}]({url})"))
        .collect();
    md.push_str(&format!("\n\n{}", links.join(" | ")));
}

#[cfg(test)]
mod tests {
    use super::*;

    use kestrel_compiler::Compiler;

    fn entity_hover_for(src: &str, needle: &str) -> Option<String> {
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/hover_test.ks", src.into());
        c.build(f);
        let mut sources = Sources::default();
        sources.set_text("/tmp/hover_test.ks".to_string(), src.to_string());
        let offset = src.find(needle).expect("needle not in source");
        entity_hover(&c, &sources, f, offset)
    }

    /// The hover at `offset`, when it is on a declaration's name.
    fn entity_hover(
        c: &Compiler,
        sources: &Sources,
        file: Entity,
        offset: usize,
    ) -> Option<String> {
        let (world, root) = (c.world(), c.root());
        match semantic::target_at(world, root, file, offset)? {
            Target::Entity(_) => hover_at(world, root, sources, file, offset).map(|(md, _)| md),
            Target::Local { .. } => None,
        }
    }

    #[test]
    fn entity_hover_renders_function_signature_and_doc() {
        let src = "module Test\n\
                   /// Adds one to its argument.\n\
                   func bump(x: lang.i64) -> lang.i64 { x + 1 }\n\
                   func caller() -> lang.i64 { bump(1) }\n";
        let pos = src.rfind("bump").unwrap();
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/hover_test.ks", src.into());
        c.build(f);
        let mut sources = Sources::default();
        sources.set_text("/tmp/hover_test.ks".to_string(), src.to_string());

        let md = entity_hover(&c, &sources, f, pos).expect("entity hover");
        assert!(md.contains("func bump(x: lang.i64) -> lang.i64"), "{md}");
        assert!(md.contains("Adds one to its argument."), "{md}");
    }

    #[test]
    fn entity_hover_renders_struct_signature() {
        let src = "module Test\n\
                   /// A 2D point.\n\
                   struct Point { var x: lang.i64; var y: lang.i64; }\n\
                   func at() -> Point { Point(x: 1, y: 2) }\n";
        // Cursor on `Point` inside `func at() -> Point {}`.
        let pos = src.find("-> Point").unwrap() + "-> ".len();
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/hover_struct.ks", src.into());
        c.build(f);
        let mut sources = Sources::default();
        sources.set_text("/tmp/hover_struct.ks".to_string(), src.to_string());
        let _ = (pos, &sources, &c, f);
        // Type-position hovers aren't yet supported (see follow-up note).
        // For now, verify cursor on the struct's declaration name renders.
        let decl_pos = src.find("struct Point").unwrap() + "struct ".len();
        let md = entity_hover(&c, &sources, f, decl_pos).expect("entity hover");
        assert!(md.contains("struct Point"), "{md}");
        assert!(md.contains("A 2D point."), "{md}");
        // Struct body should be trimmed.
        assert!(!md.contains("var x:"), "body should be trimmed: {md}");
    }

    #[test]
    fn entity_hover_on_decl_identifier() {
        let src = "module Test\n\
                   /// Greets you.\n\
                   func greet() -> lang.i64 { 0 }\n";
        let md = entity_hover_for(src, "greet").expect("hover");
        assert!(md.contains("func greet()"), "{md}");
        assert!(md.contains("Greets you."), "{md}");
    }

    #[test]
    fn entity_hover_suppressed_for_local_variable() {
        // Cursor on a local should NOT render the enclosing function's
        // signature. It should return None so the caller falls back to
        // the inferred-type renderer.
        let src = "module Test\n\
                   func foo() -> lang.i64 {\n  \
                     let x = 42;\n  \
                     x\n\
                   }\n";
        // Cursor on the bare `x` reference (last occurrence).
        let pos = src.rfind("x").unwrap();
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/hover_local.ks", src.into());
        c.build(f);
        let mut sources = Sources::default();
        sources.set_text("/tmp/hover_local.ks".to_string(), src.to_string());
        let result = entity_hover(&c, &sources, f, pos);
        assert!(result.is_none(), "entity hover fired on local: {result:?}");
    }

    #[test]
    fn entity_link_returns_file_uri() {
        let src = "module Test\nstruct Point {}\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/link.ks", src.into());
        c.build(f);
        let mut sources = Sources::default();
        sources.set_text("/tmp/link.ks".to_string(), src.to_string());

        use kestrel_ast_builder::{FileId as F, Name as N};
        let point = c
            .world()
            .iter_component::<N>()
            .find(|(e, n)| n.0 == "Point" && c.world().get::<F>(*e).map(|f2| f2.0) == Some(f))
            .map(|(e, _)| e)
            .expect("Point entity");
        let link = entity_link(c.world(), &sources, point).expect("link");
        assert!(link.starts_with("file:///tmp/link.ks#L"), "{link}");
    }

    #[test]
    fn collect_type_links_walks_generic_args() {
        let src = "module Test\nstruct Box[T] {}\nstruct Inner {}\nfunc f() -> Box[Inner] { Box[Inner]() }\n";
        let mut c = Compiler::new();
        let f = c.set_source("/tmp/links.ks", src.into());
        c.build(f);
        let mut sources = Sources::default();
        sources.set_text("/tmp/links.ks".to_string(), src.to_string());

        use kestrel_ast_builder::{FileId as F, Name as N};
        let world = c.world();
        let find = |name: &str| {
            world
                .iter_component::<N>()
                .find(|(e, n)| n.0 == name && world.get::<F>(*e).map(|f2| f2.0) == Some(f))
                .map(|(e, _)| e)
                .unwrap()
        };
        let box_e = find("Box");
        let inner_e = find("Inner");
        let ty = ResolvedTy::Named {
            entity: box_e,
            args: vec![ResolvedTy::Named {
                entity: inner_e,
                args: vec![],
            }],
        };
        let mut links = Vec::new();
        collect_type_links(world, &sources, &ty, &mut links);
        assert_eq!(links.len(), 2, "expected Box + Inner");
        assert_eq!(links[0].1, "Box");
        assert_eq!(links[1].1, "Inner");
    }

    /// The hover at `offset` and the source it covers, in a one-file program.
    fn hover_in(src: &str, offset: usize) -> (String, String) {
        let mut c = Compiler::new();
        let path = "/tmp/hover_in.ks";
        let f = c.set_source(path, src.into());
        c.build(f);
        let mut sources = Sources::default();
        sources.set_text(path.to_string(), src);
        let (md, range) = hover_at(c.world(), c.root(), &sources, f, offset).expect("hover");
        (md, src[range].to_string())
    }

    #[test]
    fn pattern_hover_for_let_binding() {
        // A binding is not an expression, so its type comes from the local.
        let src = "module T\nstruct P { var x: lang.i64 }\nfunc f(p: P) {\n    let z = p;\n}\n";
        let (md, covered) = hover_in(src, src.find("let z").unwrap() + "let ".len());
        assert_eq!(covered, "z");
        assert!(md.contains("let z: P"), "{md}");
    }

    #[test]
    fn pattern_hover_var_keyword() {
        let src = "module T\nstruct P { var x: lang.i64 }\nfunc f(p: P) {\n    var z = p;\n}\n";
        let (md, _) = hover_in(src, src.find("var z").unwrap() + "var ".len());
        assert!(md.contains("var z: P"), "{md}");
    }

    #[test]
    fn a_parameter_and_its_function_hover_separately() {
        let src =
            "module T\nfunc apply(f: (lang.i64) -> lang.i64, x: lang.i64) -> lang.i64 { f(x) }\n";
        let (md, covered) = hover_in(src, src.find("apply").unwrap());
        assert_eq!(covered, "apply");
        assert!(md.contains("func apply(f:"), "{md}");
        let (md, covered) = hover_in(src, src.find("x:").unwrap());
        assert_eq!(covered, "x");
        assert!(md.contains("let x: "), "{md}");
    }

    #[test]
    fn a_deprecated_function_says_so() {
        let src = "module T\n/// Old news.\n@deprecated(\"slow\", replacement: \"new\")\n\
                   func old() -> lang.i64 { 1 }\n";
        let (md, _) = hover_in(src, src.find("old()").unwrap());
        assert!(
            md.starts_with("```kestrel\n@deprecated(\"slow\", replacement: \"new\")\nfunc old()"),
            "{md}"
        );
        assert!(
            md.contains("**`old` is deprecated: slow; use 'new' instead**"),
            "{md}"
        );
        assert!(md.ends_with("Old news."), "{md}");
    }

    #[test]
    fn an_attribute_explains_itself() {
        let src = "module T\n@deprecated\nfunc old() -> lang.i64 { 1 }\n";
        let (md, covered) = hover_in(src, src.find("deprecated").unwrap());
        assert_eq!(covered, "deprecated");
        assert!(md.contains("Warns at every use"), "{md}");
    }

    #[test]
    fn entity_hover_renders_doc_with_visibility() {
        // Doc comments placed before `public` end up inside the Visibility
        // node, not as direct children of the decl.
        let src = "module Test\n\
                   /// Public-facing message.\n\
                   public func greet() -> lang.i64 { 0 }\n";
        let md = entity_hover_for(src, "greet").expect("hover");
        assert!(md.contains("public func greet()"), "{md}");
        assert!(md.contains("Public-facing message."), "{md}");
    }

    /// G26: the receiver of `B.Item.zero()` is a `TypeRef`, not a `Def`.
    /// Hovering `Item` there must render the associated type declaration.
    #[test]
    fn entity_hover_on_projection_receiver_names_assoc_type() {
        let src = "module T\n\
                   protocol Zero { static func zero() -> Self }\n\
                   protocol Producer { type Item; func produce() -> Item }\n\
                   func make[B](b: B) -> B.Item where B: Producer, B.Item: Zero { B.Item.zero() }\n";
        let needle = src.find("B.Item.zero").unwrap() + "B.".len();
        let md = entity_hover_for(src, &src[needle..]).expect("hover on `Item`");
        assert!(md.contains("type Item"), "{md}");
    }
}
