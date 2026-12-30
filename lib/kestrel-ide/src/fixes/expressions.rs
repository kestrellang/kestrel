//! Fixes for expressions and statements.

use super::*;

impl Site<'_> {
    // ===== E002 =====

    pub(super) fn remove_unreachable(&self) -> Option<Fix> {
        let range = with_line(&self.text(), self.range.clone());
        Some(Fix::only(
            "Remove unreachable code",
            vec![self.replace(range, "")],
        ))
    }

    // ===== E157 =====

    pub(super) fn unchain(&self) -> Option<Fix> {
        let question = own_token(&self.node(K::ExprOptionalBind)?, K::Question)?;
        Some(Fix::only(
            "Change '?.' to '.'",
            vec![self.swap(&question, "")],
        ))
    }

    // ===== E641, E642 =====

    /// The user has to check the contract first, so this is only an option.
    pub(super) fn mark_unsafe(&self) -> Option<Fix> {
        let token = self.token()?;
        let mut operand = token
            .parent_ancestors()
            .find(|n| n.kind() == K::Expression)?;
        // `unsafe` goes before the call it covers and any prefix operator.
        while let Some(outer) = operand.parent() {
            let is_prefix = outer.kind() == K::ExprUnary;
            let is_start = first_token_start(&outer) == first_token_start(&operand)
                && matches!(outer.kind(), K::ExprCall | K::ExprPath | K::Expression);
            if !is_prefix && !is_start && outer.kind() != K::Expression {
                break;
            }
            operand = outer;
        }
        Some(Fix::option(
            "Mark as 'unsafe', once you have checked its contract",
            vec![self.insert_before(&operand, "unsafe ")?],
        ))
    }

    pub(super) fn unmark_unsafe(&self) -> Option<Fix> {
        let title = "Remove the unneeded 'unsafe'";
        if let Some(marked) = self.node(K::ExprUnsafe) {
            let keyword = own_token(&marked, K::Unsafe)?;
            return Some(Fix::only(title, vec![self.remove(&keyword)]));
        }
        // Without the keyword a block would be a closure, so only one that
        // holds a single value can lose its braces too.
        let marked = self.node(K::ExprUnsafeBlock)?;
        let block = marked.children().find(|n| n.kind() == K::CodeBlock)?;
        let mut items = block.children();
        let (value, None) = (items.next()?, items.next()) else {
            return None;
        };
        if value.kind() != K::Expression {
            return None;
        }
        let value = value.text().to_string();
        let extent = first_token_start(&marked)?..last_token(&marked)?.text_range().end().into();
        Some(Fix::only(title, vec![self.replace(extent, value.trim())]))
    }

    // ===== E701 =====

    /// `\\xFF`, which only reaches 7F, as `\\u{FF}`.
    pub(super) fn escape_as_unicode(&self) -> Option<Fix> {
        let text = self.text();
        let digits = text.get(self.range.clone())?.strip_prefix("\\x")?;
        let escape = format!("\\u{{{digits}}}");
        Some(Fix::only(
            format!("Change to '{escape}'"),
            vec![self.replace(self.range.clone(), escape)],
        ))
    }
}
