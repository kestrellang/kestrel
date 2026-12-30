//! Fixes for written types.

use super::*;

impl Site<'_> {
    // ===== E144 =====

    /// A protocol isn't a type: say whether a box holds the value, or, in a
    /// signature, that it has one type which stays hidden.
    pub(super) fn hold_protocol(&self) -> Vec<Fix> {
        let Some(name) = self.token() else {
            return Vec::new();
        };
        let hold = |holder: &str| {
            Fix::option(
                format!("Change to '{holder} {}'", name.text()),
                vec![Edit::insert(self.file, start(&name), format!("{holder} "))],
            )
        };
        let mut fixes = vec![hold("any")];
        let mut around = name.parent_ancestors().skip_while(|n| {
            matches!(
                n.kind(),
                K::PathElement | K::Path | K::TyPath | K::Ty | K::TyRef | K::TyMutRef
            )
        });
        if around
            .next()
            .is_some_and(|n| matches!(n.kind(), K::Parameter | K::ReturnType))
        {
            fixes.push(hold("some"));
        }
        let preferred = fixes.len() == 1;
        fixes.iter_mut().for_each(|f| f.preferred = preferred);
        fixes
    }

    // ===== E626 =====

    /// Store closures that own what they capture.
    pub(super) fn own_closure(&self) -> Vec<Fix> {
        let Some(decl) = self.decl_node() else {
            return Vec::new();
        };
        let views = || {
            let functions = decl.descendants().filter(|n| n.kind() == K::TyFunction);
            functions.filter(|n| {
                let is_nested = n
                    .ancestors()
                    .skip(1)
                    .any(|outer| outer.kind() == K::TyFunction);
                let is_boxed = own_token(n, K::Identifier).is_some();
                let is_c = n.children().any(|c| c.kind() == K::Attribute);
                !is_nested && !is_boxed && !is_c
            })
        };
        let own = |kind: &str| {
            let edits: Option<Vec<Edit>> = views()
                .map(|view| match own_token(&view, K::Mutating) {
                    Some(mutating) => Some(self.swap(&mutating, kind)),
                    None => self.insert_before(&view, &format!("{kind} ")),
                })
                .collect();
            edits.filter(|e| !e.is_empty())
        };
        let any = own("any").map(|e| Fix::option("Store an 'any' closure", e));
        let once = own("any consuming")
            .map(|e| Fix::option("Store an 'any consuming' closure, called once", e));
        any.into_iter().chain(once).collect()
    }

    // ===== E812, E813 =====

    /// `escaping (…)` and `consuming (…)` as the boxed kinds they are now.
    pub(super) fn box_closure(&self) -> Option<Fix> {
        let kind = self.token()?;
        let boxed = match kind.kind() {
            K::Consuming => "any consuming",
            _ => "any",
        };
        Some(Fix::only(
            format!("Change to '{boxed}'"),
            vec![self.swap(&kind, boxed)],
        ))
    }
}
