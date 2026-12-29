//! Fixes for attributes.

use super::*;

impl Site<'_> {
    // ===== E461, E904 =====

    pub(super) fn respell_attribute(&self) -> Option<Fix> {
        let token = self.identifier()?;
        self.respell(&token, suggest(token.text(), registry::names())?)
    }

    pub(super) fn respell_attribute_label(&self) -> Option<Fix> {
        let token = self.identifier()?;
        let attribute = token
            .parent_ancestors()
            .find(|n| n.kind() == K::Attribute)?;
        let name = attribute
            .descendants_with_tokens()
            .filter_map(|e| e.into_token())
            .find(|t| t.kind() == K::Identifier)?;
        let labels = registry::lookup(name.text())?.params.iter();
        self.respell(
            &token,
            suggest(token.text(), labels.filter_map(|p| p.label))?,
        )
    }

    pub(super) fn respell(&self, token: &SyntaxToken, name: &str) -> Option<Fix> {
        let range = token.text_range();
        Some(Fix::only(
            format!("Change to '{name}'"),
            vec![self.replace(range.start().into()..range.end().into(), name)],
        ))
    }

    // ===== E903, E914, E950: misspelt arguments =====

    /// Use the closest of the values `message` says are expected.
    pub(super) fn respell_value(&self, message: &str) -> Option<Fix> {
        let token = self.identifier()?;
        let (_, expected) = message.split_once("expected ")?;
        let values: Vec<&str> = quoted(expected)
            .filter_map(|v| v.strip_prefix('.'))
            .collect();
        let value = match values.as_slice() {
            [only] => only,
            _ => suggest(token.text(), values.iter().copied())?,
        };
        // An argument that isn't a `.Value` at all has to be rewritten.
        let dot = token.prev_token()?;
        (dot.kind() == K::Dot).then(|| self.respell(&token, value))?
    }

    pub(super) fn capitalize_platform(&self) -> Option<Fix> {
        let token = self.identifier()?;
        let (first, rest) = token.text().split_at_checked(1)?;
        self.respell(&token, &format!("{}{rest}", first.to_ascii_uppercase()))
    }

    pub(super) fn respell_derived(&self) -> Option<Fix> {
        let token = self.identifier()?;
        let names = DeriveKind::ALL.into_iter().map(|k| k.name());
        self.respell(&token, suggest(token.text(), names)?)
    }

    // ===== E904, E907, E953: arguments =====

    /// Put a positional argument before the labelled ones.
    pub(super) fn move_positional(&self) -> Option<Fix> {
        let argument = self.argument()?;
        let is_labelled = |n: &SyntaxNode| own_token(n, K::Colon).is_some();
        if is_labelled(&argument) {
            return None;
        }
        let arguments: Vec<_> = siblings(&argument).collect();
        let first = arguments.iter().find(|a| is_labelled(a))?;
        let text = argument.text().to_string();
        let edits = vec![
            self.insert_before(first, &format!("{}, ", text.trim()))?,
            self.remove_argument(&argument)?,
        ];
        Some(Fix::only("Move before the labelled arguments", edits))
    }

    pub(super) fn remove_repeated_argument(&self, message: &str) -> Option<Fix> {
        message.contains("given twice").then_some(())?;
        let edit = self.remove_argument(&self.argument()?)?;
        Some(Fix::only("Remove the repeated argument", vec![edit]))
    }

    pub(super) fn remove_extra_argument(&self) -> Option<Fix> {
        let edit = self.remove_argument(&self.argument()?)?;
        Some(Fix::only("Remove the extra argument", vec![edit]))
    }

    /// Stop deriving what is already there, or can't be derived.
    pub(super) fn remove_derived(&self, message: &str) -> Option<Fix> {
        let argument = self.argument()?;
        let name = argument.text().to_string();
        let title = format!("Remove '{}' from '@derive'", name.trim());
        let edit = match siblings(&argument).count() {
            1 => self.remove_attribute()?.edits.pop()?,
            _ => self.remove_argument(&argument)?,
        };
        Some(Fix {
            // What is there already could go instead.
            preferred: message.contains("listed twice") || message.contains("is not derived"),
            ..Fix::only(title, vec![edit])
        })
    }

    // ===== E958 =====

    pub(super) fn derive_parent(&self, message: &str) -> Option<Fix> {
        let parent = quoted(message).nth(2)?;
        let edit = self.insert_before(&self.argument()?, &format!("{parent}, "))?;
        Some(Fix::only(format!("Derive '{parent}' too"), vec![edit]))
    }

    // ===== E612, E647, E900, E901, E905, E910: whole attributes =====

    /// `@extern` needs a calling convention.
    pub(super) fn name_convention(&self) -> Option<Fix> {
        let decl = self.decl_node()?;
        let list = decl.children().find(|n| n.kind() == K::AttributeList)?;
        let name = list
            .children()
            .filter_map(|a| own_token(&a, K::Identifier))
            .find(|t| t.text() == "extern")?;
        let arguments = name
            .parent()?
            .children()
            .find(|n| n.kind() == K::AttributeArgs);
        let edit = match arguments {
            None => self.insert_after(&name, "(.C)"),
            Some(arguments) => {
                let text = if arguments.children().next().is_some() {
                    ".C, "
                } else {
                    ".C"
                };
                self.insert_after(&own_token(&arguments, K::LParen)?, text)
            },
        };
        Some(Fix::only("Use the C calling convention", vec![edit]))
    }

    /// Give the function named here a C entry point.
    pub(super) fn export_function(&self) -> Option<Fix> {
        let names = FileNames::new(self.world, self.root, self.file)?;
        let token = self.identifier()?;
        let Role::Symbol(Target::Entity(function)) = names.role(&token) else {
            return None;
        };
        // One in another file may not be the user's to change.
        if self.world.get::<FileId>(function)?.0 != self.file
            || self.world.get::<NodeKind>(function) != Some(&NodeKind::Function)
        {
            return None;
        }
        let declared = self.world.get::<DeclSpan>(function)?.0.range().start;
        let text = self.text();
        let indent = indent_at(&text, declared);
        let attribute = format!("@export(.C)\n{indent}");
        Some(Fix::only(
            "Add '@export(.C)' to the function",
            vec![Edit::insert(self.file, declared, attribute)],
        ))
    }

    pub(super) fn remove_attribute(&self) -> Option<Fix> {
        let attribute = self
            .token()?
            .parent_ancestors()
            .find(|n| n.kind() == K::Attribute)?;
        let name = own_token(&attribute, K::Identifier)?;
        let last = last_token(&attribute)?;
        let extent = first_token_start(&attribute)?..last.text_range().end().into();
        let whole_line = with_line(&self.text(), extent.clone());
        let extent = if whole_line == extent {
            // Something follows on the line; it moves up to the start.
            let after = next_token(&last)?;
            let is_space = after.kind() == K::Whitespace;
            let gap = if is_space { after.text().len() } else { 0 };
            extent.start..extent.end + gap
        } else {
            whole_line
        };
        Some(Fix::only(
            format!("Remove '@{}'", name.text()),
            vec![self.replace(extent, "")],
        ))
    }

    fn argument(&self) -> Option<SyntaxNode> {
        self.token()?
            .parent_ancestors()
            .find(|n| n.kind() == K::AttributeArg)
    }

    /// Remove one of an attribute's arguments, or the whole list when it is
    /// the only one.
    fn remove_argument(&self, argument: &SyntaxNode) -> Option<Edit> {
        let end = |n: &SyntaxNode| last_token(n).map(|t| usize::from(t.text_range().end()));
        let arguments: Vec<_> = siblings(argument).collect();
        let at = arguments.iter().position(|a| a == argument)?;
        let extent = if at > 0 {
            end(&arguments[at - 1])?..end(argument)?
        } else if let Some(next) = arguments.get(1) {
            first_token_start(argument)?..first_token_start(next)?
        } else {
            let list = argument.parent()?;
            first_token_start(&list)?..end(&list)?
        };
        Some(self.replace(extent, ""))
    }
}

/// The arguments of the attribute that `argument` is one of, in order.
fn siblings(argument: &SyntaxNode) -> impl Iterator<Item = SyntaxNode> + use<> {
    let list = argument.parent();
    let children = list.into_iter().flat_map(|l| l.children());
    children.filter(|n| n.kind() == K::AttributeArg)
}
