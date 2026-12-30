//! Fixes for matches and patterns.

use super::*;

impl Site<'_> {
    // ===== E305 =====

    /// Add an arm for each value the match misses, or one for the rest.
    pub(super) fn add_missing_arms(&self) -> Vec<Fix> {
        let mut fixes = Vec::new();
        let Some((matched, missing)) = self.incomplete_match() else {
            return fixes;
        };
        if !missing.is_empty() && missing.iter().all(is_writable) {
            let arms = missing.iter().map(|w| w.to_string()).collect();
            fixes.extend(self.add_arms(&matched, "Add the missing cases", arms));
        }
        fixes.extend(self.add_arms(&matched, "Add a '_' arm", vec!["_".into()]));
        fixes
    }

    pub(super) fn incomplete_match(&self) -> Option<(ast::ExprMatch, Vec<Witness>)> {
        let body = self.body()?;
        let id = self.expr(&body, |e| matches!(e, HirExpr::Match { .. }))?;
        let hir = &body.lowered.body;
        let HirExpr::Match {
            scrutinee, arms, ..
        } = &hir.exprs[id]
        else {
            return None;
        };
        let ctx = self.world.query_context();
        let typed = ctx.query(InferBody {
            entity: body.entity,
            root: self.root,
        })?;
        let ty = typed.expr_types.get(scrutinee)?;
        let site = MatchSite::of(&ctx, self.root, body.entity);
        let missing = check_match(hir, &ctx, site, ty, arms).missing_patterns;
        Some((ast::ExprMatch::cast(self.expr_node(&body, id)?)?, missing))
    }

    pub(super) fn add_arms(
        &self,
        matched: &ast::ExprMatch,
        title: &str,
        patterns: Vec<String>,
    ) -> Option<Fix> {
        let mut edits = Vec::new();
        if let Some(last) = matched.match_arms().last() {
            let range = last.syntax().text_range();
            let comma = last
                .syntax()
                .siblings_with_tokens(rowan::Direction::Next)
                .skip(1)
                .find(|e| !e.kind().is_trivia());
            let ends_with_comma = comma.is_some_and(|e| e.kind() == K::Comma)
                || last_token(last.syntax()).is_some_and(|t| t.kind() == K::Comma);
            if !ends_with_comma {
                let end = usize::from(range.end());
                edits.push(self.replace(end..end, ","));
            }
        }
        let arms: Vec<String> = patterns
            .iter()
            .map(|p| format!("{p} => {PLACEHOLDER},"))
            .collect();
        edits.push(self.insert_before_brace(&matched.r_brace_token()?, &arms, false));
        Some(Fix {
            title: title.into(),
            edits,
            preferred: false,
        })
    }

    // ===== E318 =====

    pub(super) fn swap_bounds(&self) -> Option<Fix> {
        let range = self.node(K::RangePattern)?;
        let is_operator = |k: K| matches!(k, K::DotDotEquals | K::DotDotLess);
        let mut tokens = range.children_with_tokens().filter_map(|e| e.into_token());
        let operator = tokens.find(|t| is_operator(t.kind()))?;
        let text = self.text();
        let end = self.range.start + text[self.range.clone()].trim_end().len();
        let low = first_token_start(&range)?..start(&operator);
        let high = operator.text_range().end().into()..end;
        let (low_text, high_text) = (text[low.clone()].trim_end(), text[high.clone()].trim());
        Some(Fix::only(
            "Swap the bounds",
            vec![self.replace(low, high_text), self.replace(high, low_text)],
        ))
    }

    // ===== E321 =====

    pub(super) fn ignore_other_fields(&self) -> Option<Fix> {
        let pattern = self.node(K::StructPattern)?;
        let brace = own_token(&pattern, K::RBrace)?;
        let inside = pattern
            .descendants_with_tokens()
            .filter_map(|e| e.into_token())
            .filter(|t| !t.kind().is_trivia() && *t != brace);
        let last = inside.last()?;
        let rest = match last.kind() {
            K::Comma | K::LBrace => " ..",
            _ => ", ..",
        };
        Some(Fix::only(
            "Ignore the other fields with '..'",
            vec![self.insert_after(&last, rest)],
        ))
    }
}

/// Whether a missing value can be written as the pattern that matches it.
fn is_writable(witness: &Witness) -> bool {
    match witness {
        Witness::Any | Witness::Bool(_) | Witness::Literal(_) => true,
        Witness::EnumCase { args, .. } | Witness::Tuple(args) => args.iter().all(is_writable),
        Witness::Array(_) | Witness::Struct { .. } | Witness::Range { .. } => false,
    }
}
