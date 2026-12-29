//! Fixes for names: importing them and replacing them.

use super::*;

impl Site<'_> {
    // ===== E132, E476 =====

    /// Import the name the problem starts at, from each module that has it.
    pub(super) fn import(&self, wanted: &dyn Fn(Entity) -> bool) -> Vec<Fix> {
        let names = FileNames::new(self.world, self.root, self.file);
        let (Some(names), Some(token)) = (names, self.identifier()) else {
            return Vec::new();
        };
        let Some(context) = names.enclosing_decl(&token) else {
            return Vec::new();
        };
        let mut found = importable(self.world, self.root, context, |name| name == token.text());
        found.retain(|i| wanted(i.entity));
        ktrace!(
            "fixes",
            "'{}' in {context:?} is offered by {found:?}",
            token.text()
        );
        let preferred = found.len() == 1;
        let fixes = found.iter().filter_map(|item| {
            Some(Fix {
                title: format!("Import '{}' from '{}'", item.name, item.module),
                edits: vec![import_edit(&names, item)?],
                preferred,
            })
        });
        fixes.collect()
    }

    // ===== E908, E913 =====

    /// Use what `replacement:` says, when it is a plain name.
    pub(super) fn use_replacement(&self) -> Option<Fix> {
        let names = FileNames::new(self.world, self.root, self.file)?;
        let ctx = self.world.query_context();
        names
            .identifiers()
            .filter(|t| {
                let at = t.text_range();
                self.range.start <= at.start().into() && usize::from(at.end()) <= self.range.end
            })
            .find_map(|token| {
                let Role::Symbol(Target::Entity(entity)) = names.role(&token) else {
                    return None;
                };
                let replacement = ctx.query(UseRestrictionOf { entity })?.replacement?;
                let is_name = |c: char| c.is_alphanumeric() || c == '_';
                (replacement.chars().all(is_name)).then(|| self.respell(&token, &replacement))?
            })
            .map(|fix| Fix {
                title: fix.title.replace("Change to", "Use"),
                ..fix
            })
    }
}
