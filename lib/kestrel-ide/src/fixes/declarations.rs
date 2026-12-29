//! Fixes for the keywords and bodies of declarations.

use super::*;

impl Site<'_> {
    // ===== E200, E203, E210 =====

    /// Change the `let` of the variable `message` calls immutable. The
    /// problem is at the variable, at a member of it, or at a borrow of
    /// either.
    pub(super) fn make_variable(&self, message: &str) -> Option<Fix> {
        let name = quoted(message).next()?;
        self.make_root_variable(|root| root == name)
    }

    /// Change the `let` of the variable whose member is reported, when
    /// `is_wanted` accepts its name.
    fn make_root_variable(&self, is_wanted: impl Fn(&str) -> bool) -> Option<Fix> {
        let body = self.body()?;
        let place = self
            .token()?
            .parent_ancestors()
            .find(|n| n.kind() == K::Expression)?;
        let variable = place
            .descendants_with_tokens()
            .filter_map(|e| e.into_token())
            .find(|t| t.kind() == K::Identifier)?;
        let at = start(&variable);
        let expr = semantic::expr_at(self.world, body.entity, &body.lowered, at)?;
        let HirExpr::Local(local, _) = body.lowered.body.exprs[expr] else {
            return None;
        };
        let name = &body.lowered.body.locals[local].name;
        if !is_wanted(name) {
            return None;
        }
        let keyword = self.let_keyword_of(&body, local)?;
        Some(Fix::only(
            format!("Change 'let' to 'var' for '{name}'"),
            vec![self.swap(&keyword, "var")],
        ))
    }

    /// The `let` of the statement that declares `local`. `None` when no
    /// `let` statement does (a parameter, a pattern binding, a `var`, or a
    /// local the source does not spell).
    pub(super) fn let_keyword_of(
        &self,
        body: &InBody,
        local: kestrel_hir::res::LocalId,
    ) -> Option<SyntaxToken> {
        let binding = body.lowered.source_map.local_source(local)?.binding;
        let decl = binding
            .to_node(&self.syntax)
            .ancestors()
            .find_map(ast::VariableDeclaration::cast)?;
        // The binding must be the declaration's own pattern, not one nested
        // in its initializer (a closure parameter, a match arm).
        let own_pattern = decl.pattern()?.syntax().text_range();
        own_pattern
            .contains_range(binding.text_range())
            .then(|| decl.let_token())?
    }

    // ===== E209 =====

    pub(super) fn make_constant(&self) -> Option<Fix> {
        let decl = self
            .token()?
            .parent_ancestors()
            .find_map(ast::VariableDeclaration::cast)?;
        let pattern = decl.pattern()?.syntax().children().next()?;
        if pattern.kind() != K::BindingPattern {
            return None;
        }
        let keyword = own_token(decl.syntax(), K::Var)?;
        Some(Fix::only(
            "Change 'var' to 'let'",
            vec![self.swap(&keyword, "let")],
        ))
    }

    // ===== E201, E210 =====

    /// A field that can't be assigned is a `let`, or a member of one.
    pub(super) fn make_assignable(&self, message: &str) -> Option<Fix> {
        message.contains("immutable field '").then_some(())?;
        let through_variable = || {
            let place = self.token()?.parent()?;
            let through_call = place.descendants().any(|n| n.kind() == K::ExprCall);
            (!through_call).then(|| self.make_root_variable(|_| true))?
        };
        self.make_field_variable(message).or_else(through_variable)
    }

    /// Change the `let` of the field `message` calls immutable, when it is
    /// declared in this file.
    pub(super) fn make_field_variable(&self, message: &str) -> Option<Fix> {
        let (_, field) = message.split_once("immutable field '")?;
        let field = field.split('\'').next()?;
        let names = FileNames::new(self.world, self.root, self.file)?;
        let is_here = |t: &SyntaxToken| self.range.contains(&start(t)) && t.text() == field;
        let token = names.identifiers().find(is_here)?;
        let Role::Symbol(Target::Entity(declared)) = names.role(&token) else {
            return None;
        };
        if self.world.get::<FileId>(declared)?.0 != self.file {
            return None;
        }
        let node = self.world.get::<CstNode>(declared)?.0.to_node(&self.syntax);
        // Assigning a reference writes through it, whatever the field is.
        let is_reference = |ty: SyntaxNode| {
            let mut within = ty.children();
            within.any(|n| matches!(n.kind(), K::TyRef | K::TyMutRef))
        };
        if (node.children()).any(|n| n.kind() == K::Ty && is_reference(n)) {
            return None;
        }
        let keyword = own_token(&node, K::Let)?;
        Some(Fix::only(
            format!("Change 'let' to 'var' for the field '{field}'"),
            vec![self.swap(&keyword, "var")],
        ))
    }

    // ===== E413, E638, E639 =====

    pub(super) fn declare_var(&self) -> Option<Fix> {
        let keyword = own_token(&self.decl_node()?, K::Let)?;
        Some(Fix::only(
            "Change 'let' to 'var'",
            vec![self.swap(&keyword, "var")],
        ))
    }

    // ===== E429 =====

    pub(super) fn make_indirect(&self) -> Option<Fix> {
        // Reported at the enum, or at the case that contains it.
        let decl = self
            .token()?
            .parent_ancestors()
            .find(|n| n.kind() == K::EnumDeclaration)?;
        let keyword = own_token(&decl, K::Enum)?;
        Some(Fix::only(
            "Make the enum 'indirect'",
            vec![Edit::insert(self.file, start(&keyword), "indirect ")],
        ))
    }

    // ===== E623 =====

    pub(super) fn add_body(&self) -> Option<Fix> {
        let decl = self.decl_node()?;
        let returns = decl.children().any(|n| n.kind() == K::ReturnType);
        let body = if returns {
            format!(" {{ {PLACEHOLDER} }}")
        } else {
            " {}".into()
        };
        Some(Fix::only(
            "Add a body",
            vec![self.insert_after(&last_token(&decl)?, &body)],
        ))
    }

    // ===== Parameters: E480, E503, E611, E625 =====

    /// Give `param` the convention `keyword`, or none.
    pub(super) fn set_convention(
        &self,
        param: &ast::Parameter,
        keyword: Option<&str>,
    ) -> Option<Fix> {
        let name = param.pattern()?.syntax().text().to_string();
        let name = name.trim();
        let is = param.mutating_token().or(param.consuming_token());
        let (title, edit) = match (is, keyword) {
            (Some(is), Some(keyword)) => (
                format!("Change '{}' to '{keyword}' for '{name}'", is.text()),
                self.swap(&is, keyword),
            ),
            (Some(is), None) => (
                format!("Remove '{}' from '{name}'", is.text()),
                self.remove(&is),
            ),
            (None, Some(keyword)) => (
                format!("Declare '{name}' as '{keyword}'"),
                self.insert_before(param.syntax(), &format!("{keyword} "))?,
            ),
            (None, None) => return None,
        };
        Some(Fix::only(title, vec![edit]))
    }

    /// Callers have to give the value up, so this is only an option.
    pub(super) fn take_ownership(&self, message: &str) -> Option<Fix> {
        message.contains("borrowed, not owned").then_some(())?;
        let name = quoted(message).next()?;
        let param = self
            .token()?
            .parent_ancestors()
            .find_map(|n| parameter(&n, name))?;
        Some(Fix {
            preferred: false,
            ..self.set_convention(&param, Some("consuming"))?
        })
    }

    /// Move the convention of `mutating x: &T` into its type.
    pub(super) fn drop_parameter_keyword(&self) -> Option<Fix> {
        let param = self
            .token()?
            .parent_ancestors()
            .find_map(ast::Parameter::cast)?;
        let reference = param.ty()?.syntax().children().next()?;
        if !matches!(reference.kind(), K::TyRef | K::TyMutRef) {
            return None;
        }
        let mut fix = self.set_convention(&param, None)?;
        if param.mutating_token().is_some() && reference.kind() == K::TyRef {
            let ampersand = own_token(&reference, K::Ampersand)?;
            fix.title = "Move 'mutating' into the type".into();
            fix.edits.push(self.insert_after(&ampersand, "mutating "));
        }
        Some(fix)
    }

    /// `mutating x: T` as the pointer C can write through.
    pub(super) fn pass_pointer(&self, message: &str) -> Option<Fix> {
        let param = parameter(&self.decl_node()?, quoted(message).next()?)?;
        let ty = param.ty()?;
        let edits = vec![
            self.remove(&param.mutating_token()?),
            self.insert_before(ty.syntax(), "&mutating ")?,
        ];
        Some(Fix::only("Pass a '&mutating' pointer", edits))
    }

    /// Give each parameter that is a closure the convention its kind needs.
    pub(super) fn match_closure_kind(&self) -> Vec<Fix> {
        let Some(decl) = self.decl_node() else {
            return Vec::new();
        };
        let mut fixes: Vec<Fix> = parameters(&decl)
            .filter_map(|param| {
                let function = param.ty()?.syntax().children().next()?;
                let is_function = function.kind() == K::TyFunction;
                let (keyword, declared) = if own_token(&function, K::Mutating).is_some() {
                    ("mutating", param.mutating_token())
                } else {
                    own_token(&function, K::Consuming)?;
                    ("consuming", param.consuming_token())
                };
                (is_function && declared.is_none())
                    .then(|| self.set_convention(&param, Some(keyword)))?
            })
            .collect();
        // The problem names the declaration, not the parameter.
        let preferred = fixes.len() == 1;
        fixes.iter_mut().for_each(|f| f.preferred = preferred);
        fixes
    }
}

/// The parameters `decl` itself declares.
fn parameters(decl: &SyntaxNode) -> impl Iterator<Item = ast::Parameter> + use<> {
    let list = decl.children().find_map(ast::ParameterList::cast);
    list.into_iter()
        .flat_map(|l| l.syntax().children().filter_map(ast::Parameter::cast))
}

pub(super) fn parameter(decl: &SyntaxNode, name: &str) -> Option<ast::Parameter> {
    let is_named = |p: &ast::Parameter| {
        p.pattern()
            .is_some_and(|p| p.syntax().text().to_string().trim() == name)
    };
    parameters(decl).find(is_named)
}
