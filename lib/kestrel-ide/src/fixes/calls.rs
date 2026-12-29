//! Fixes for calls: their labels, their type arguments, how they are piped.

use super::*;

impl Site<'_> {
    // ===== E113 =====

    /// Spell a call's labels as the one declaration that takes this many
    /// arguments does.
    pub(super) fn correct_labels(&self) -> Option<Fix> {
        let body = self.body()?;
        let call = self.expr(&body, |e| {
            matches!(
                e,
                HirExpr::Call { .. } | HirExpr::MethodCall { .. } | HirExpr::ImplicitMember { .. }
            )
        })?;
        let node = self.expr_node(&body, call)?;
        let arguments: Vec<_> = ast::ExprCall::cast(node)?
            .argument_list()?
            .arguments()
            .collect();

        let typed = self.world.query_context().query(InferBody {
            entity: body.entity,
            root: self.root,
        });
        let hir = &body.lowered.body;
        let candidates = callees(
            self.world,
            hir,
            typed.as_deref(),
            call,
            body.entity,
            self.root,
        )?;
        let mut fitting = candidates
            .iter()
            .flat_map(|&e| self.callables(e))
            .filter(|c| c.params.len() == arguments.len());
        let (callable, None) = (fitting.next()?, fitting.next()) else {
            return None;
        };

        let labels = arguments.iter().zip(&callable.params);
        let edits: Vec<Edit> = labels
            .filter_map(|(argument, param)| self.relabel(argument, param))
            .collect();
        if edits.is_empty() {
            return None;
        }
        Some(Fix::only("Correct the argument labels", edits))
    }

    /// What a call to `entity` can bind to: itself, or a type's initializers.
    pub(super) fn callables(&self, entity: Entity) -> Vec<&Callable> {
        if let Some(callable) = self.world.get::<Callable>(entity) {
            return vec![callable];
        }
        let members = self.world.children_of(entity).iter();
        members
            .filter(|&&m| self.world.get::<NodeKind>(m) == Some(&NodeKind::Initializer))
            .filter_map(|&m| self.world.get::<Callable>(m))
            .collect()
    }

    pub(super) fn relabel(&self, argument: &ast::Argument, param: &AstParam) -> Option<Edit> {
        let value = argument.expression()?;
        let value_start = first_token_start(value.syntax())?;
        // Only an identifier before a `:` is a label.
        let label = argument.colon_token().and(argument.label());
        match (label, &param.label) {
            (Some(is), Some(should)) if is.text() == should => None,
            (Some(is), Some(should)) => {
                let range = is.text_range();
                Some(self.replace(range.start().into()..range.end().into(), should))
            },
            (Some(is), None) => {
                Some(self.replace(usize::from(is.text_range().start())..value_start, ""))
            },
            (None, Some(should)) => {
                Some(self.replace(value_start..value_start, format!("{should}: ")))
            },
            (None, None) => None,
        }
    }

    /// A struct without initializers takes its fields' names, which the
    /// message gives.
    pub(super) fn name_field(&self, message: &str) -> Option<Fix> {
        message.contains(", but expected '").then_some(())?;
        let mut names = quoted(message).skip(1);
        let (written, expected) = (names.next()?, names.next()?);
        let call = ast::ExprCall::cast(self.node(K::ExprCall)?)?;
        let label = call
            .argument_list()?
            .arguments()
            .filter_map(|a| a.colon_token().and(a.label()))
            .find(|l| l.text() == written)?;
        self.respell(&label, expected)
    }

    // ===== E116 =====

    pub(super) fn call_method(&self, message: &str) -> Option<Fix> {
        message.contains("must be called").then_some(())?;
        let body = self.body()?;
        // Naming a method through its type has the same code; it needs a
        // receiver, not a call.
        self.expr(&body, |e| matches!(e, HirExpr::Field { .. }))?;
        let end = self.range.end;
        Some(Fix::only(
            "Call the method",
            vec![self.replace(end..end, "()")],
        ))
    }

    // ===== E102, E107, E113: pipes =====

    /// Write a pipe the way its message says to.
    pub(super) fn repair_pipe(&self, message: &str) -> Option<Fix> {
        let pipe = self.node(K::ExprBinary)?;
        own_token(&pipe, K::PipeGreater)?;
        let right = pipe
            .children()
            .filter(|n| n.kind() == K::Expression)
            .last()?;

        let coalesce = right.children().find(|n| n.kind() == K::ExprBinary);
        if let Some(coalesce) = coalesce.filter(|n| own_token(n, K::QuestionQuestion).is_some()) {
            let function = coalesce.children().next()?;
            let edits = vec![
                self.insert_before(&pipe, "(")?,
                self.insert_after(&last_token(&function)?, ")"),
            ];
            return Some(Fix::only("Parenthesize the pipe", edits));
        }

        // The other messages end with the call to write.
        let call = message.split('`').rev().nth(1)?;
        if !call.contains('_') {
            return None;
        }
        let extent = first_token_start(&right)?..last_token(&right)?.text_range().end().into();
        Some(Fix::only(
            format!("Change to '{call}'"),
            vec![self.replace(extent, call)],
        ))
    }

    // ===== E107: conversions =====

    /// The conversions that can lose something, for a `T(from: x)` that
    /// could.
    pub(super) fn convert_explicitly(&self) -> Vec<Fix> {
        let Some((label, conversions)) = self.lossy_conversion() else {
            return Vec::new();
        };
        let fix = |conversion: &&str| Fix {
            title: format!("Convert with '{conversion}:'"),
            edits: vec![self.swap(&label, conversion)],
            preferred: conversions.len() == 1,
        };
        conversions.iter().map(fix).collect()
    }

    /// The `from` label of the call, and the labels that work instead.
    fn lossy_conversion(&self) -> Option<(SyntaxToken, &'static [&'static str])> {
        let body = self.body()?;
        let call = self.expr(&body, |e| matches!(e, HirExpr::Call { .. }))?;
        let HirExpr::Call { callee, args, .. } = &body.lowered.body.exprs[call] else {
            return None;
        };
        let (HirExpr::Def(target, ..), [argument]) =
            (&body.lowered.body.exprs[*callee], args.as_slice())
        else {
            return None;
        };
        let ctx = self.world.query_context();
        let typed = ctx.query(InferBody {
            entity: body.entity,
            root: self.root,
        })?;
        let ResolvedTy::Named { entity: source, .. } = typed.expr_types.get(&argument.value)?
        else {
            return None;
        };
        let node = ast::ExprCall::cast(self.expr_node(&body, call)?)?;
        let label = node.argument_list()?.arguments().next()?.label()?;
        let labels = lossy_conversions(&ctx, self.root, *target, *source);
        (label.text() == "from" && !labels.is_empty()).then_some((label, labels))
    }

    // ===== E113, E131: type arguments =====

    pub(super) fn drop_type_arguments(&self, message: &str) -> Option<Fix> {
        let (_, counts) = message.split_once("too many type arguments: expected ")?;
        let wanted: usize = counts.split(',').next()?.trim().parse().ok()?;
        let list = self
            .token()?
            .parent_ancestors()
            .find(|n| n.kind() == K::TypeArgumentList)?;
        if wanted == 0 {
            return self.remove_type_argument_list(&list);
        }
        let arguments: Vec<_> = list.children().collect();
        let kept = last_token(arguments.get(wanted - 1)?)?;
        let end = last_token(arguments.last()?)?.text_range().end();
        Some(Fix::only(
            "Remove the extra type arguments",
            vec![self.replace(kept.text_range().end().into()..end.into(), "")],
        ))
    }

    pub(super) fn drop_empty_type_arguments(&self) -> Option<Fix> {
        let path = self.token()?.parent()?;
        let list = path.children().find(|n| n.kind() == K::TypeArgumentList)?;
        self.remove_type_argument_list(&list)
    }

    fn remove_type_argument_list(&self, list: &SyntaxNode) -> Option<Fix> {
        let extent = first_token_start(list)?..last_token(list)?.text_range().end().into();
        Some(Fix::only(
            "Remove the type arguments",
            vec![self.replace(extent, "")],
        ))
    }
}
