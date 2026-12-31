//! What each identifier in a file names.
//!
//! [`FileNames`] answers one question, "what does this token name?", for
//! every feature that asks it: hover, definition, references, rename,
//! highlights, the hierarchies and semantic colouring. It decides from the
//! token's place in the syntax tree and from the queries the compiler itself
//! uses to resolve that place (`BodySourceMap` and `InferBody` in a body, the
//! type-path and import resolvers elsewhere), never from spans or spelling.

use std::collections::HashMap;

use kestrel_ast_builder::{CstNode, DeclSpan, FileId, Name, NodeKind, OpaqueTypeParam, Valued};
use kestrel_debug::ktrace;
use kestrel_hecs::{Entity, World};
use kestrel_hir::body::{HirExpr, HirPat};
use kestrel_hir_lower::LoweredBody;
use kestrel_hir_lower::source_map::token_at;
use kestrel_name_res::scope::{ImportTarget, resolve_import_path};
use kestrel_name_res::{ResolveTypePath, SelfTypeEntity, TypeResolution};
use kestrel_syntax_tree::{SyntaxKind as K, SyntaxNode, SyntaxNodePtr, SyntaxToken};
use kestrel_type_infer::InferBody;
use kestrel_type_infer::result::ResolvedTy;
use rowan::{TextRange, TextSize};

use crate::semantic::{Target, lowered_body, resolve_expr};

/// What an identifier is doing where it stands.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    /// It names a declaration or a local.
    Symbol(Target),
    /// It names several overloads, and nothing says which.
    Overloaded,
    /// The label of an argument, or of a parameter that has its own name.
    Label,
    /// A parameter's name, where no body binds it (a protocol requirement).
    Parameter,
    /// An attribute's name (`derive` in `@derive(Equatable)`).
    Attribute,
    /// Part of an attribute's arguments.
    AttributeArgument,
    /// A contextual keyword (`any`, `ref`, `lazy`, …).
    Keyword,
    /// A name that does not resolve.
    Unresolved,
}

impl Role {
    fn entity(entity: Entity) -> Role {
        Role::Symbol(Target::Entity(entity))
    }

    fn found(entity: Option<Entity>) -> Role {
        entity.map_or(Role::Unresolved, Role::entity)
    }
}

/// The declarations and bodies of one file, ready to say what its tokens
/// name. Building it scans the world once, so build one per file and ask it
/// about as many tokens as needed.
pub struct FileNames<'a> {
    world: &'a World,
    root: Entity,
    file: Entity,
    syntax: SyntaxNode,
    decls: HashMap<SyntaxNodePtr, Entity>,
    /// Every body in the file with its extent.
    bodies: Vec<(TextRange, Entity)>,
}

/// The module the `module` line of `file` names.
pub fn module_of_file(world: &World, root: Entity, file: Entity) -> Option<Entity> {
    let syntax = kestrel_ast_builder::syntax::file_root(world, file)?;
    declared_module(world, root, &syntax)
}

fn declared_module(world: &World, root: Entity, file: &SyntaxNode) -> Option<Entity> {
    let line = file.children().find(|n| n.kind() == K::ModuleDeclaration)?;
    let path = line.children().find(|n| n.kind() == K::ModulePath)?;
    module_at(world, root, identifiers(&path))
}

fn module_at(
    world: &World,
    root: Entity,
    path: impl IntoIterator<Item = SyntaxToken>,
) -> Option<Entity> {
    path.into_iter().try_fold(root, |parent, segment| {
        world.children_of(parent).iter().copied().find(|&e| {
            world.get::<NodeKind>(e) == Some(&NodeKind::Module)
                && world.get::<Name>(e).is_some_and(|n| n.0 == segment.text())
        })
    })
}

impl<'a> FileNames<'a> {
    pub fn new(world: &'a World, root: Entity, file: Entity) -> Option<Self> {
        let in_file = |e: Entity| world.get::<FileId>(e).is_some_and(|f| f.0 == file);
        Some(FileNames {
            world,
            root,
            file,
            syntax: kestrel_ast_builder::syntax::file_root(world, file)?,
            // The parameter behind `f: some P` points at the function it was
            // made for, whose name it must not take.
            decls: world
                .iter_component::<CstNode>()
                .filter(|(e, _)| in_file(*e) && !world.has::<OpaqueTypeParam>(*e))
                .map(|(e, cst)| (cst.0, e))
                .collect(),
            bodies: world
                .iter_component::<Valued>()
                .filter(|(e, _)| in_file(*e))
                .map(|(e, valued)| (valued.0.text_range(), e))
                .collect(),
        })
    }

    pub fn file(&self) -> Entity {
        self.file
    }

    /// The file's syntax tree.
    pub fn syntax(&self) -> &SyntaxNode {
        &self.syntax
    }

    /// Every identifier in the file, in source order.
    pub fn identifiers(&self) -> impl Iterator<Item = SyntaxToken> + '_ {
        self.tokens().filter(|t| t.kind() == K::Identifier)
    }

    /// Every token in the file, in source order.
    pub fn tokens(&self) -> impl Iterator<Item = SyntaxToken> + '_ {
        self.syntax
            .descendants_with_tokens()
            .filter_map(|e| e.into_token())
    }

    /// The token at `offset`, preferring an identifier the cursor touches.
    pub fn token_at(&self, offset: usize) -> Option<SyntaxToken> {
        token_at(&self.syntax, TextSize::from(offset as u32))
    }

    /// The symbol at `offset`. On an identifier, what it names; on anything
    /// else in a body (`+`, the brackets of a call), what the expression
    /// around it calls.
    pub fn target_at(&self, offset: usize) -> Option<Target> {
        let token = self.token_at(offset)?;
        if token.kind() == K::Identifier {
            return match self.role(&token) {
                Role::Symbol(target) => Some(target),
                _ => None,
            };
        }
        let (body, lowered) = self.body_around(&token)?;
        let expr = token
            .parent_ancestors()
            .find_map(|n| lowered.source_map.node_expr(&n))?;
        let ctx = self.world.query_context();
        resolve_expr(&ctx, self.root, body, &lowered.body, expr, offset)
    }

    /// The innermost declaration around `token`, or the file's module.
    pub fn enclosing_decl(&self, token: &SyntaxToken) -> Option<Entity> {
        // A declaration's node also holds the trivia and attributes before
        // it; the token is inside from the declaration's `DeclSpan` on.
        let start = usize::from(token.text_range().start());
        let starts_by = |decl: Entity| {
            self.world
                .get::<DeclSpan>(decl)
                .is_none_or(|s| s.0.start <= start)
        };
        token
            .parent_ancestors()
            .filter_map(|n| self.decl(&n))
            .find(|&decl| starts_by(decl))
            .or_else(|| self.module())
    }

    /// The module this file's `module` line names.
    pub fn module(&self) -> Option<Entity> {
        declared_module(self.world, self.root, &self.syntax)
    }

    /// The module at `path`, from the root.
    pub fn module_named(&self, path: impl IntoIterator<Item = SyntaxToken>) -> Option<Entity> {
        module_at(self.world, self.root, path)
    }

    /// The declaration whose syntax is `node`.
    pub fn decl(&self, node: &SyntaxNode) -> Option<Entity> {
        self.decls.get(&SyntaxNodePtr::new(node)).copied()
    }

    /// The smallest body around `token`, with its lowering.
    fn body_around(&self, token: &SyntaxToken) -> Option<(Entity, std::sync::Arc<LoweredBody>)> {
        let at = token.text_range();
        let (_, body) = self
            .bodies
            .iter()
            .filter(|(range, _)| range.contains_range(at))
            .min_by_key(|(range, _)| range.len())?;
        Some((*body, lowered_body(self.world, self.root, *body)?))
    }

    /// What the identifier `token` is doing here.
    pub fn role(&self, token: &SyntaxToken) -> Role {
        let Some(parent) = token.parent() else {
            return Role::Unresolved;
        };
        match parent.kind() {
            K::Attribute => Role::Attribute,
            K::AttributeArg => self.attribute_argument(token, &parent),
            K::PathElement => self.type_path_segment(token, &parent),
            K::Name => self.declared_name(token, &parent),
            K::ModulePath => self.module_path_segment(token, &parent),
            K::ImportItem => self.import_item(&parent),
            // `text` in `import std.text as text`.
            K::ImportDeclaration => parent
                .children()
                .find(|n| n.kind() == K::ModulePath)
                .and_then(|path| Some((identifiers(&path).last()?, path)))
                .map_or(Role::Unresolved, |(last, path)| {
                    self.module_path_segment(&last, &path)
                }),
            K::TypeArgBinding => self.associated_type_binding(token, &parent),
            K::Argument | K::LoopLabel | K::ExprBreak | K::ExprContinue => Role::Label,
            K::ExprPath => self.path_segment(token, &parent),
            K::EnumPattern => self.pattern_case(token, &parent),
            K::StructPattern => Role::found(self.type_named(&[token.text()], token)),
            _ if self.is_contextual_keyword(token, &parent) => Role::Keyword,
            _ => self.binding(token, &parent),
        }
    }

    /// The protocols `@derive` lists are types; other arguments are options.
    fn attribute_argument(&self, token: &SyntaxToken, arg: &SyntaxNode) -> Role {
        let attribute = arg.ancestors().find(|n| n.kind() == K::Attribute);
        let name = attribute.and_then(|a| identifiers(&a).next());
        if name.is_none_or(|n| n.text() != "derive") {
            return Role::AttributeArgument;
        }
        let segments = identifiers_through(arg, token);
        let segments: Vec<&str> = segments.iter().map(|t| t.text()).collect();
        Role::found(self.type_named(&segments, token))
    }

    /// Whether `token` is spelled like a contextual keyword in a place where
    /// the grammar has no name.
    fn is_contextual_keyword(&self, token: &SyntaxToken, parent: &SyntaxNode) -> bool {
        kestrel_lexer::CONTEXTUAL_KEYWORDS.contains(&token.text())
            && matches!(
                parent.kind(),
                K::TyAny
                    | K::TyFunction
                    | K::LazyModifier
                    | K::PropertyAccessors
                    | K::RefClause
                    | K::MutatingRefClause
                    | K::ModifyingGetterClause
                    | K::ModifyingRefClause
                    | K::WillSetClause
                    | K::DidSetClause
            )
    }

    /// A `Name` node: a declaration's own name, the member of `.Case`, or the
    /// subject of a where-clause bound.
    fn declared_name(&self, token: &SyntaxToken, name: &SyntaxNode) -> Role {
        let Some(owner) = name.parent() else {
            return Role::Unresolved;
        };
        match owner.kind() {
            K::ExprImplicitMemberAccess => self.named_by_expr(token, name),
            K::TypeBound | K::TypeEquality => Role::found(self.type_named(&[token.text()], token)),
            // `Output` in `type Addable.Output = Int64`.
            K::AssociatedTypeTarget => {
                Role::found(owner.parent().and_then(|alias| self.decl(&alias)))
            },
            _ => self
                .decl(&owner)
                .map_or_else(|| self.binding(token, name), Role::entity),
        }
    }

    /// The entity a type path resolves to in the scope of `token`.
    fn type_named(&self, segments: &[&str], token: &SyntaxToken) -> Option<Entity> {
        let (ctx, root) = (self.world.query_context(), self.root);
        let context = self.enclosing_decl(token)?;
        let segments = segments.iter().map(|s| s.to_string()).collect();
        match ctx.query(ResolveTypePath {
            segments,
            context,
            root,
        }) {
            TypeResolution::Found(entity) => Some(entity),
            TypeResolution::SelfType => ctx.query(SelfTypeEntity { context, root }),
            _ => None,
        }
    }

    /// One segment of a type path: the path up to it is resolved, so `Item`
    /// in `C.Item` is the associated type and `C` the parameter.
    fn type_path_segment(&self, token: &SyntaxToken, element: &SyntaxNode) -> Role {
        let segments = path_up_to(element);
        let segments: Vec<&str> = segments.iter().map(|t| t.text()).collect();
        match self.type_or_module(&segments, token) {
            // `Addable` in `Self.Addable.Output` says which protocol's
            // `Output`; it is no member of `Self`.
            Role::Unresolved if segments.len() > 1 => {
                Role::found(self.type_named(&[token.text()], token))
            },
            role => role,
        }
    }

    /// A dotted prefix that names a type, else a module (`std.numeric` in
    /// `std.numeric.Int64`).
    fn type_or_module(&self, segments: &[&str], token: &SyntaxToken) -> Role {
        if let Some(entity) = self.type_named(segments, token) {
            return Role::entity(entity);
        }
        self.enclosing_decl(token)
            .map_or(Role::Unresolved, |context| {
                self.import_path(segments, context)
            })
    }

    /// `Item` in `any Iterator[Item = Int64]`.
    fn associated_type_binding(&self, token: &SyntaxToken, binding: &SyntaxNode) -> Role {
        let base = binding
            .ancestors()
            .find(|n| n.kind() == K::TypeArgumentList)
            .and_then(|list| list.parent())
            .and_then(|owner| owner.children().find(|n| n.kind() == K::Path))
            .and_then(|path| path.children().filter(is_path_element).last());
        let Some(base) = base else {
            return Role::Unresolved;
        };
        let base = path_up_to(&base);
        let segments: Vec<&str> = base
            .iter()
            .chain(std::iter::once(token))
            .map(|t| t.text())
            .collect();
        Role::found(self.type_named(&segments, token))
    }

    fn module_path_segment(&self, token: &SyntaxToken, path: &SyntaxNode) -> Role {
        let segments = identifiers_through(path, token);
        if path
            .parent()
            .is_some_and(|n| n.kind() == K::ModuleDeclaration)
        {
            return Role::found(self.module_named(segments));
        }
        let Some(context) = self.import_context(path) else {
            return Role::Unresolved;
        };
        let segments: Vec<&str> = segments.iter().map(|t| t.text()).collect();
        self.import_path(&segments, context)
    }

    /// `Array` or `List` in `import std.collections.(Array as List)`.
    fn import_item(&self, item: &SyntaxNode) -> Role {
        let import = item.ancestors().find(|n| n.kind() == K::ImportDeclaration);
        let path = import.and_then(|n| n.children().find(|c| c.kind() == K::ModulePath));
        let (Some(path), Some(name)) = (path, identifiers(item).next()) else {
            return Role::Unresolved;
        };
        let Some(context) = self.import_context(&path) else {
            return Role::Unresolved;
        };
        let module: Vec<SyntaxToken> = identifiers(&path).collect();
        let segments: Vec<&str> = module
            .iter()
            .chain(std::iter::once(&name))
            .map(|t| t.text())
            .collect();
        self.import_path(&segments, context)
    }

    /// The entity an import path is resolved from: the import, or the
    /// file's module.
    fn import_context(&self, path: &SyntaxNode) -> Option<Entity> {
        path.parent()
            .and_then(|n| self.decl(&n))
            .or_else(|| self.module())
    }

    fn import_path(&self, segments: &[&str], context: Entity) -> Role {
        let path: Vec<String> = segments.iter().map(|s| s.to_string()).collect();
        let ctx = self.world.query_context();
        match resolve_import_path(&ctx, &path, context, self.root) {
            ImportTarget::Module(module) => Role::entity(module),
            ImportTarget::Member { mut members, .. } => {
                // `Array` also finds every `extend Array`.
                members.retain(|m| self.world.get::<NodeKind>(*m) != Some(&NodeKind::Extension));
                match members.as_slice() {
                    [one] => Role::entity(*one),
                    _ => Role::Overloaded,
                }
            },
            ImportTarget::Unresolved => Role::Unresolved,
        }
    }

    /// One segment of an expression path. The source map records the segments
    /// that are expressions of their own (`sq` and `w` in `sq.w`). The last
    /// segment is what the whole path names, and an earlier one that is not
    /// an expression is a type or a module (`Color` in `Color.Red`).
    fn path_segment(&self, token: &SyntaxToken, path: &SyntaxNode) -> Role {
        let is_last = identifiers(path).last().as_ref() == Some(token);
        let has_base = path.children().any(|n| n.kind() == K::Expression);
        let recorded = self
            .body_around(token)
            .and_then(|(_, body)| body.source_map.name_ref_at(token.text_range().start()));
        if is_last || has_base || recorded.is_some() {
            return self.named_by_expr(token, path);
        }
        let segments = identifiers_through(path, token);
        let segments: Vec<&str> = segments.iter().map(|t| t.text()).collect();
        self.type_or_module(&segments, token)
    }

    /// What the expression that `node` spells the name of resolves to.
    /// A name's expression is the segment itself, the node, or, for a callee,
    /// the call around it (`c` in `a.c()` is a `MethodCall`).
    fn named_by_expr(&self, token: &SyntaxToken, node: &SyntaxNode) -> Role {
        let Some((body, lowered)) = self.body_around(token) else {
            return Role::Unresolved;
        };
        let offset = token.text_range().start();
        let expr = lowered.source_map.name_ref_at(offset).or_else(|| {
            node.ancestors()
                .take_while(|n| {
                    matches!(
                        n.kind(),
                        K::Name
                            | K::ExprPath
                            | K::ExprImplicitMemberAccess
                            | K::Expression
                            | K::ExprCall
                    )
                })
                .find_map(|n| lowered.source_map.node_expr(&n))
        });
        let Some(expr) = expr else {
            ktrace!(
                "names",
                "`{}` in a {:?} has no expression",
                token.text(),
                node.kind()
            );
            return Role::Unresolved;
        };
        if matches!(lowered.body.exprs[expr], HirExpr::OverloadSet { .. }) {
            return self.called_overload(node, &lowered, body);
        }
        let ctx = self.world.query_context();
        let target = resolve_expr(&ctx, self.root, body, &lowered.body, expr, offset.into());
        if target.is_none() {
            let expr = &lowered.body.exprs[expr];
            ktrace!("names", "`{}` is an unresolved {expr:?}", token.text());
        }
        target.map_or(Role::Unresolved, Role::Symbol)
    }

    /// The overload the call around `callee` picked.
    fn called_overload(&self, callee: &SyntaxNode, lowered: &LoweredBody, body: Entity) -> Role {
        let call = callee
            .ancestors()
            .skip(1)
            .take_while(|n| matches!(n.kind(), K::Expression | K::ExprCall))
            .find(|n| n.kind() == K::ExprCall)
            .and_then(|call| lowered.source_map.node_expr(&call));
        let typed = self.world.query_context().query(InferBody {
            entity: body,
            root: self.root,
        });
        call.zip(typed)
            .and_then(|(call, typed)| typed.resolutions.get(&call).copied())
            .map_or(Role::Overloaded, Role::entity)
    }

    /// `Leaf` in the pattern `.Leaf(value: v)`.
    fn pattern_case(&self, token: &SyntaxToken, pattern: &SyntaxNode) -> Role {
        let Some((body, lowered)) = self.body_around(token) else {
            return Role::Unresolved;
        };
        let pat = pattern
            .ancestors()
            .take_while(|n| matches!(n.kind(), K::EnumPattern | K::Pattern))
            .find_map(|n| lowered.source_map.node_pat(&n));
        let Some(pat) = pat else {
            return Role::Unresolved;
        };
        if let HirPat::Variant { entity, .. } = &lowered.body.pats[pat] {
            return Role::entity(*entity);
        }
        let typed = self.world.query_context().query(InferBody {
            entity: body,
            root: self.root,
        });
        let case = typed
            .as_ref()
            .and_then(|t| t.implicit_variant_types.get(&pat))
            .and_then(nominal_entity)
            .and_then(|e| {
                self.world.children_of(e).iter().copied().find(|c| {
                    self.world.get::<NodeKind>(*c) == Some(&NodeKind::EnumCase)
                        && self
                            .world
                            .get::<Name>(*c)
                            .is_some_and(|n| n.0 == token.text())
                })
            });
        Role::found(case)
    }

    /// An identifier that binds: a local, a parameter, or a parameter's or
    /// payload's label.
    fn binding(&self, token: &SyntaxToken, parent: &SyntaxNode) -> Role {
        let at = token.text_range().start();
        // A parameter is bound by the body of the declaration it belongs to,
        // which its own position is outside of.
        let bodies = [
            self.body_around(token).map(|(body, _)| body),
            self.enclosing_decl(token)
                .filter(|d| self.world.has::<Valued>(*d)),
        ];
        let local = bodies.into_iter().flatten().find_map(|body| {
            let id = lowered_body(self.world, self.root, body)?
                .source_map
                .local_declared_at(at)?;
            Some(Role::Symbol(Target::Local { body, id }))
        });
        if let Some(local) = local {
            return local;
        }
        match parent.kind() {
            K::Parameter | K::EnumCaseParameter | K::EnumPatternArg | K::StructPatternField => {
                Role::Label
            },
            _ if parent.ancestors().any(|n| n.kind() == K::Parameter) => Role::Parameter,
            _ if parent.ancestors().any(|n| n.kind() == K::EnumCaseParameter) => Role::Label,
            _ => Role::Unresolved,
        }
    }
}

fn is_path_element(node: &SyntaxNode) -> bool {
    node.kind() == K::PathElement
}

/// The identifiers directly under `node`.
fn identifiers(node: &SyntaxNode) -> impl Iterator<Item = SyntaxToken> {
    node.children_with_tokens()
        .filter_map(|e| e.into_token())
        .filter(|t| t.kind() == K::Identifier)
}

/// The identifiers directly under `node`, up to and including `last`.
fn identifiers_through(node: &SyntaxNode, last: &SyntaxToken) -> Vec<SyntaxToken> {
    identifiers(node)
        .take_while(|t| t.text_range().end() <= last.text_range().end())
        .collect()
}

/// The names of a type path up to and including `element`.
fn path_up_to(element: &SyntaxNode) -> Vec<SyntaxToken> {
    let end = element.text_range().end();
    element
        .parent()
        .into_iter()
        .flat_map(|path| path.children().filter(is_path_element).collect::<Vec<_>>())
        .take_while(|e| e.text_range().end() <= end)
        .filter_map(|e| identifiers(&e).next())
        .collect()
}

/// The struct or enum a matched value is, looking through a reference.
fn nominal_entity(ty: &ResolvedTy) -> Option<Entity> {
    match ty {
        ResolvedTy::Named { entity, .. } => Some(*entity),
        ResolvedTy::Ref { pointee, .. } => nominal_entity(pointee),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use kestrel_compiler::Compiler;

    fn build(src: &str) -> (Compiler, Entity) {
        let mut c = Compiler::new();
        let file = c.set_source("/tmp/names.ks", src.into());
        c.build(file);
        (c, file)
    }

    /// The name of the entity at `offset`, or a word for what else is there.
    fn named_at(c: &Compiler, file: Entity, offset: usize) -> String {
        let names = FileNames::new(c.world(), c.root(), file).expect("file");
        let token = names.token_at(offset).expect("token");
        match names.role(&token) {
            Role::Symbol(Target::Entity(e)) => c
                .world()
                .get::<Name>(e)
                .map_or("<unnamed>".into(), |n| n.0.clone()),
            other => format!("{other:?}"),
        }
    }

    #[test]
    fn a_type_in_a_signature_names_the_type() {
        let src = "module T\nstruct Point { var x: lang.i64 }\nfunc f(p: Point) {}\n";
        let (c, f) = build(src);
        let cursor = src.find("p: Point").unwrap() + "p: Po".len();
        let names = FileNames::new(c.world(), c.root(), f).unwrap();
        let token = names.token_at(cursor).unwrap();
        assert_eq!(token.text(), "Point");
        assert_eq!(named_at(&c, f, cursor), "Point");
    }

    /// `x` labels an argument; it does not name what the call calls.
    #[test]
    fn a_function_that_takes_a_some_type_keeps_its_name() {
        for some in ["some P", "some (lang.i64) -> lang.i64"] {
            let src = format!("module T\nprotocol P {{}}\nfunc apply(f: {some}) {{}}\n");
            let (c, f) = build(&src);
            assert_eq!(named_at(&c, f, src.find("apply").unwrap()), "apply");
        }
    }

    #[test]
    fn labels_are_not_the_callee() {
        let src = "module T\nstruct Point { var x: lang.i64 }\nfunc f() { Point(x: 1); }\n";
        let (c, f) = build(src);
        let call = src.find("Point(").unwrap();
        assert_eq!(named_at(&c, f, call), "Point");
        assert_eq!(named_at(&c, f, call + "Point(".len()), "Label");
    }

    #[test]
    fn an_enum_prefix_and_its_case_are_separate_names() {
        let src = "module T\nenum Color { case Red; }\nfunc f() -> Color { Color.Red }\n";
        let (c, f) = build(src);
        let at = src.find("Color.Red").unwrap();
        assert_eq!(named_at(&c, f, at), "Color");
        assert_eq!(named_at(&c, f, at + "Color.".len()), "Red");
    }

    #[test]
    fn where_clauses_and_conformances_name_types() {
        let src = "module T\nprotocol P { type Item }\nstruct S: P { type Item = lang.i64 }\n\
                   func f[A](a: A) where A: P, A.Item: P {}\n";
        let (c, f) = build(src);
        let conformance = src.find("S: P").unwrap() + 3;
        assert_eq!(named_at(&c, f, conformance), "P");
        let bound = src.find("where A: P").unwrap();
        assert_eq!(named_at(&c, f, bound + "where ".len()), "A");
        assert_eq!(named_at(&c, f, bound + "where A: ".len()), "P");
        let item = src.find("A.Item").unwrap() + "A.".len();
        assert_eq!(named_at(&c, f, item), "Item");
    }

    #[test]
    fn a_pattern_names_its_case() {
        let src = "module T\nenum Tree { case Leaf(value: lang.i64) }\n\
                   func f(t: Tree) { match t { .Leaf(value: v) => {} } }\n";
        let (c, f) = build(src);
        let case = src.find(".Leaf").unwrap() + 1;
        assert_eq!(named_at(&c, f, case), "Leaf");
        assert_eq!(named_at(&c, f, src.rfind("value:").unwrap()), "Label");
    }
}
