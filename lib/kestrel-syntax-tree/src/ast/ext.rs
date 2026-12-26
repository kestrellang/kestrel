//! Hand-written conveniences on the generated views.
//!
//! The generated accessors name each child the grammar declares; this file
//! adds what needs more than that: shared "has a …" traits so one helper can
//! read the same part of every declaration, and text extraction for the
//! small leaf nodes (`Name`, `Path`, `ModulePath`, `Visibility`).

use super::{AstNode, support};
use crate::{SyntaxKind, SyntaxToken};

use super::generated::*;

/// A declaration with a `Name` child.
pub trait HasName: AstNode {
    fn name(&self) -> Option<Name> {
        support::child(self.syntax())
    }

    /// The declared name's text.
    fn name_text(&self) -> Option<String> {
        self.name()?.text()
    }
}

/// A declaration with a `Visibility` child (empty when no keyword is written).
pub trait HasVisibility: AstNode {
    fn visibility(&self) -> Option<Visibility> {
        support::child(self.syntax())
    }
}

/// A declaration that may carry `@attributes`.
pub trait HasAttributes: AstNode {
    fn attribute_list(&self) -> Option<AttributeList> {
        support::child(self.syntax())
    }

    /// Every attribute, in source order.
    fn attributes(&self) -> impl Iterator<Item = Attribute> {
        self.attribute_list()
            .into_iter()
            .flat_map(|list| list.attributes())
    }
}

/// A declaration that may have `[T, …]` and `where …`.
pub trait HasGenerics: AstNode {
    fn type_parameter_list(&self) -> Option<TypeParameterList> {
        support::child(self.syntax())
    }

    fn where_clause(&self) -> Option<WhereClause> {
        support::child(self.syntax())
    }
}

/// A declaration that may have `: P, Q`.
pub trait HasConformances: AstNode {
    fn conformance_list(&self) -> Option<ConformanceList> {
        support::child(self.syntax())
    }
}

/// A declaration that may be `static`.
pub trait HasStatic: AstNode {
    fn is_static(&self) -> bool {
        support::child::<StaticModifier>(self.syntax()).is_some()
    }
}

/// A declaration that may be `unsafe`. The modifier is found by kind, so
/// `unsafe static` and `static unsafe` read the same.
pub trait HasUnsafe: AstNode {
    fn is_unsafe(&self) -> bool {
        support::child::<UnsafeModifier>(self.syntax()).is_some()
    }
}

macro_rules! impl_trait {
    ($tr:ident: $($t:ident),* $(,)?) => { $(impl $tr for $t {})* };
}

impl_trait!(HasName: StructDeclaration, EnumDeclaration, ProtocolDeclaration,
    FunctionDeclaration, FieldDeclaration, TypeAliasDeclaration, EnumCaseDeclaration,
    TypeParameter, EnumCaseParameter, Parameter);
impl_trait!(HasVisibility: StructDeclaration, EnumDeclaration, ProtocolDeclaration,
    FunctionDeclaration, FieldDeclaration, TypeAliasDeclaration, InitializerDeclaration,
    SubscriptDeclaration, EnumCaseDeclaration);
impl_trait!(HasAttributes: StructDeclaration, EnumDeclaration, ProtocolDeclaration, ExtensionDeclaration, DeinitDeclaration,
    FunctionDeclaration, FieldDeclaration, TypeAliasDeclaration, InitializerDeclaration,
    SubscriptDeclaration, EnumCaseDeclaration);
impl_trait!(HasGenerics: StructDeclaration, EnumDeclaration, ProtocolDeclaration,
    FunctionDeclaration, TypeAliasDeclaration, InitializerDeclaration, SubscriptDeclaration,
    ExtensionDeclaration);
impl_trait!(HasConformances: StructDeclaration, EnumDeclaration, ProtocolDeclaration,
    TypeAliasDeclaration, ExtensionDeclaration);
impl_trait!(HasStatic: FunctionDeclaration, FieldDeclaration, SubscriptDeclaration);
impl_trait!(HasUnsafe: FunctionDeclaration, FieldDeclaration, SubscriptDeclaration,
    InitializerDeclaration, ProtocolDeclaration);

impl Name {
    pub fn text(&self) -> Option<String> {
        Some(self.identifier_token()?.text().to_string())
    }
}

impl Path {
    /// The identifier of each element, in order.
    pub fn segments(&self) -> Vec<String> {
        self.segment_tokens()
            .map(|t| t.text().to_string())
            .collect()
    }

    pub fn segment_tokens(&self) -> impl Iterator<Item = SyntaxToken> {
        self.path_elements().filter_map(|e| e.identifier_token())
    }
}

impl ModulePath {
    /// The identifier tokens of `A.B.C`, in order.
    pub fn segment_tokens(&self) -> impl Iterator<Item = SyntaxToken> {
        self.syntax()
            .children_with_tokens()
            .filter_map(|e| e.into_token())
            .filter(|t| t.kind() == SyntaxKind::Identifier)
    }
}

/// The four visibility keywords.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VisibilityKind {
    Public,
    Private,
    Internal,
    Fileprivate,
}

impl Visibility {
    /// The written keyword, or `None` for an empty `Visibility` node.
    pub fn kind(&self) -> Option<VisibilityKind> {
        let token = super::first_token(self.syntax())?;
        Some(match token.kind() {
            SyntaxKind::Public => VisibilityKind::Public,
            SyntaxKind::Private => VisibilityKind::Private,
            SyntaxKind::Internal => VisibilityKind::Internal,
            SyntaxKind::Fileprivate => VisibilityKind::Fileprivate,
            _ => return None,
        })
    }
}

impl ImportDeclaration {
    /// `import M.(A, B)` — whether an item list was written.
    pub fn has_item_list(&self) -> bool {
        self.l_paren_token().is_some()
    }
}

impl TyFunction {
    /// Every kind token before the parameter list, in order: the holder
    /// (`any`, contextual so an `Identifier`) then the calling keyword
    /// (`mutating` / `consuming`), each optional. Tokens inside the
    /// `TyList` belong to the parameters.
    pub fn kind_tokens(&self) -> Vec<SyntaxToken> {
        self.syntax()
            .children_with_tokens()
            .take_while(|e| e.kind() != SyntaxKind::TyList)
            .filter_map(|e| e.into_token())
            .filter(|t| !t.kind().is_trivia())
            .collect()
    }

    /// The convention attribute of a C function type (`@extern(.C)`).
    pub fn convention(&self) -> Option<Attribute> {
        self.syntax()
            .children()
            .take_while(|n| n.kind() != SyntaxKind::TyList)
            .find_map(Attribute::cast)
    }
}

impl TypeAliasDeclaration {
    /// The alias's own name: the last `Name` of a qualified target
    /// (`Item` in `type Iterator.Item = …`), else the plain `Name`.
    pub fn alias_name(&self) -> Option<Name> {
        match self.associated_type_target() {
            Some(target) => target.name(),
            None => HasName::name(self),
        }
    }
}

impl FieldDeclaration {
    /// The accessor block, written before or after the initializer.
    pub fn property_accessors(&self) -> Option<PropertyAccessors> {
        self.property_accessorses().next()
    }

    /// The `= expr` initializer.
    pub fn expression(&self) -> Option<Expression> {
        self.expressions().next()
    }

    /// `lazy let|var`. The grammar takes `lazy` before or after `static`
    /// (`lazy static var`, `static lazy var`), hence `lazy_modifiers`.
    pub fn is_lazy(&self) -> bool {
        support::child::<LazyModifier>(self.syntax()).is_some()
    }

    /// Instance storage the user declared: not `static`, not `lazy` (its
    /// storage is a hidden cache), and no accessors except observers (an
    /// observed property stays stored). The syntactic twin of
    /// `FieldClass::is_declared_storage`, for passes that read source (derive).
    pub fn is_declared_instance_storage(&self) -> bool {
        !self.is_static()
            && !self.is_lazy()
            && self
                .property_accessors()
                .is_none_or(|acc| acc.is_observer_only())
    }

    /// `var name?: T`: a failable place.
    pub fn is_failable(&self) -> bool {
        self.failable_marker().is_some()
    }
}

impl PropertyAccessors {
    pub fn modifying_getter(&self) -> Option<ModifyingGetterClause> {
        support::child(self.syntax())
    }

    pub fn modifying_ref_clause(&self) -> Option<ModifyingRefClause> {
        support::child(self.syntax())
    }

    pub fn will_set(&self) -> Option<WillSetClause> {
        support::child(self.syntax())
    }

    pub fn did_set(&self) -> Option<DidSetClause> {
        support::child(self.syntax())
    }

    /// Only `willSet` / `didSet` clauses: no read or write provider and no
    /// `{ expr }` shorthand body.
    pub fn is_observer_only(&self) -> bool {
        self.code_block().is_none()
            && self.get_token().is_none()
            && self.accessor_clauses().next().is_some()
            && self.accessor_clauses().all(|c| {
                matches!(
                    c,
                    AccessorClause::WillSetClause(_) | AccessorClause::DidSetClause(_)
                )
            })
    }

    /// The first accessor clause written a second time (`get {} get {}`).
    /// The per-kind accessors above return the first clause of a kind, so a
    /// repeat is otherwise invisible.
    pub fn repeated_clause(&self) -> Option<AccessorClause> {
        let mut seen: Vec<SyntaxKind> = Vec::new();
        self.accessor_clauses().find(|c| {
            let kind = c.syntax().kind();
            let repeated = seen.contains(&kind);
            seen.push(kind);
            repeated
        })
    }

    /// Declares `willSet` and/or `didSet` observers.
    pub fn has_observers(&self) -> bool {
        self.will_set().is_some() || self.did_set().is_some()
    }

    pub fn getter(&self) -> Option<GetterClause> {
        support::child(self.syntax())
    }

    pub fn setter(&self) -> Option<SetterClause> {
        support::child(self.syntax())
    }

    pub fn ref_clause(&self) -> Option<RefClause> {
        support::child(self.syntax())
    }

    pub fn mutating_ref_clause(&self) -> Option<MutatingRefClause> {
        support::child(self.syntax())
    }

    /// A getter is declared: a `get { … }` clause or a bodyless `get`
    /// requirement.
    pub fn declares_get(&self) -> bool {
        self.getter().is_some() || self.get_token().is_some()
    }

    /// A setter is declared: a `set { … }` clause or a bodyless `set`
    /// requirement.
    pub fn declares_set(&self) -> bool {
        self.setter().is_some() || self.set_token().is_some()
    }

    /// Any accessor *body* is written. A bodyless block (`{ get }`,
    /// `{ get set }`) only declares how storage may be accessed; a bodied
    /// accessor (`{ get { … } }`, the `{ expr }` shorthand, `{ set { … } }`,
    /// `{ ref { … } }`) replaces storage with computation.
    pub fn has_body(&self) -> bool {
        self.code_block().is_some()
            || self.getter().is_some_and(|g| g.code_block().is_some())
            || self.setter().is_some_and(|s| s.code_block().is_some())
            || self.ref_clause().is_some_and(|r| r.code_block().is_some())
            || self
                .mutating_ref_clause()
                .is_some_and(|r| r.code_block().is_some())
            || self.modifying_getter().is_some()
            || self.modifying_ref_clause().is_some()
    }
}
