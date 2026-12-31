//! Fixes for what a type implements.

use super::*;

impl Site<'_> {
    // ===== E454 =====

    /// Copy the requirement `message` says is missing into the type.
    pub(super) fn implement_requirement(&self, message: &str) -> Option<Fix> {
        let mut quoted = quoted(message);
        let (_, method, protocol) = (quoted.next()?, quoted.next()?, quoted.next()?);
        let decl = self.declaration()?;
        let requirement = self.requirement(decl, protocol, method)?;
        let stub = self.stub(requirement)?;

        let node = self.world.get::<CstNode>(decl)?.0.to_node(&self.syntax);
        let brace = node
            .descendants_with_tokens()
            .filter_map(|e| e.into_token())
            .filter(|t| t.kind() == K::RBrace)
            .last()?;
        let is_public = node
            .children()
            .any(|n| n.kind() == K::Visibility && n.text().to_string().trim() == "public");
        let visibility = if is_public { "public " } else { "" };
        let member = format!("{visibility}{stub} {{ {PLACEHOLDER} }}");
        Some(Fix::only(
            format!("Implement '{method}' from '{protocol}'"),
            vec![self.insert_before_brace(&brace, &[member], true)],
        ))
    }

    /// `method` of the `protocol` that `decl` conforms to, or one of the
    /// protocols that one refines. `None` when it has several: the message
    /// doesn't say which is missing.
    pub(super) fn requirement(&self, decl: Entity, protocol: &str, method: &str) -> Option<Entity> {
        let ctx = self.world.query_context();
        let conformances = |e: Entity| {
            let list = self.world.get::<kestrel_ast_builder::Conformances>(e);
            let items = list.map(|l| l.0.as_slice()).unwrap_or_default();
            items
                .iter()
                .filter_map(|item| {
                    let ConformanceItem::Positive(ty, ..) = item else {
                        return None;
                    };
                    match resolve_annotation(&ctx, ty, e, self.root) {
                        TypeResolution::Found(p) => Some(p),
                        _ => None,
                    }
                })
                .collect::<Vec<_>>()
        };
        let named = |e: Entity, name: &str| self.world.get::<Name>(e).is_some_and(|n| n.0 == name);

        let mut pending = conformances(decl);
        let mut seen = Vec::new();
        while let Some(p) = pending.pop() {
            if seen.contains(&p) {
                continue;
            }
            seen.push(p);
            if named(p, protocol) {
                let is_method = |e: Entity| match self.world.get::<NodeKind>(e) {
                    Some(NodeKind::Function) => named(e, method),
                    Some(NodeKind::Initializer) => method == "init",
                    _ => false,
                };
                let mut found =
                    (self.world.children_of(p).iter().copied()).filter(|&e| is_method(e));
                let (Some(only), None) = (found.next(), found.next()) else {
                    return None;
                };
                return Some(only);
            }
            pending.extend(conformances(p));
        }
        None
    }

    /// A requirement as written, without its attributes, comments and `;`.
    pub(super) fn stub(&self, requirement: Entity) -> Option<String> {
        let file = self.world.get::<FileId>(requirement)?.0;
        let text = file_root(self.world, file)?.text().to_string();
        let declared = text.get(self.world.get::<DeclSpan>(requirement)?.0.range())?;
        Some(declared.trim().trim_end_matches(';').trim_end().to_string())
    }

    // ===== E469, E477 =====

    /// Give a parameter the convention the requirement declares.
    pub(super) fn match_convention(&self, message: &str) -> Option<Fix> {
        let mut quoted = quoted(message);
        let (name, method, protocol) = (quoted.next()?, quoted.next()?, quoted.next()?);
        let declared = self.declaration()?;
        let required = self.requirement(self.world.parent_of(declared)?, protocol, method)?;
        let params = |e: Entity| self.world.get::<Callable>(e).map(|c| c.params.as_slice());
        let position = params(declared)?.iter().position(|p| p.name == name)?;
        let wanted = params(required)?.get(position)?;
        // A reference-typed parameter spells its convention in its type.
        if wanted.by_ref || params(declared)?.get(position)?.by_ref {
            return None;
        }
        let keyword = match (wanted.is_consuming, wanted.is_mut) {
            (true, _) => Some("consuming"),
            (false, true) => Some("mutating"),
            (false, false) => None,
        };
        self.set_convention(&declarations::parameter(&self.decl_node()?, name)?, keyword)
    }

    /// Give a method the receiver the requirement declares.
    pub(super) fn match_receiver(&self, message: &str) -> Option<Fix> {
        message.contains("wrong receiver kind").then_some(())?;
        let mut quoted = quoted(message);
        let (method, protocol) = (quoted.next()?, quoted.next()?);
        let declared = self.declaration()?;
        let required = self.requirement(self.world.parent_of(declared)?, protocol, method)?;
        let keyword = match self.world.get::<Callable>(required)?.receiver {
            None => Some("static"),
            Some(ReceiverKind::Mutating) => Some("mutating"),
            Some(ReceiverKind::Consuming) => Some("consuming"),
            Some(ReceiverKind::Borrowing) => None,
        };

        let node = self.decl_node()?;
        let func = own_token(&node, K::Func)?;
        let modifier = node.children().find(|n| n.kind() == K::StaticModifier);
        let is = modifier
            .and_then(|m| own_token(&m, K::Static))
            .or_else(|| own_token(&node, K::Mutating))
            .or_else(|| own_token(&node, K::Consuming));
        let (title, edit) = match (is, keyword) {
            (Some(is), Some(keyword)) => (
                format!("Change '{}' to '{keyword}'", is.text()),
                self.swap(&is, keyword),
            ),
            (Some(is), None) => (format!("Remove '{}'", is.text()), self.remove(&is)),
            (None, Some(keyword)) => (
                format!("Make '{method}' '{keyword}'"),
                Edit::insert(self.file, start(&func), format!("{keyword} ")),
            ),
            (None, None) => return None,
        };
        Some(Fix::only(title, vec![edit]))
    }

    // ===== E644 =====

    /// The conformance promises something, so this is only an option.
    pub(super) fn trust_conformance(&self) -> Option<Fix> {
        let protocol = self.token()?;
        Some(Fix::option(
            "Conform as 'unsafe', once you have checked its contract",
            vec![Edit::insert(self.file, start(&protocol), "unsafe ")],
        ))
    }
}
