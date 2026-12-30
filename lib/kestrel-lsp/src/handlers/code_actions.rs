//! `textDocument/codeAction` — the fixes [`kestrel_ide::fixes`] knows for the
//! diagnostics under the cursor.

use std::collections::HashMap;

use kestrel_ide::fixes::{Fix, Problem, fixes};
use tower_lsp_server::ls_types::{
    CodeAction, CodeActionKind, CodeActionOrCommand, CodeActionParams, CodeActionResponse,
    Diagnostic, NumberOrString, TextEdit, Uri, WorkspaceEdit,
};

use crate::request::{DocumentCx, document_of, in_document};
use crate::server::SharedState;

pub async fn handle(state: SharedState, params: CodeActionParams) -> Option<CodeActionResponse> {
    let only = params.context.only.unwrap_or_default();
    if !only.is_empty() && !only.iter().any(|k| includes(k, &CodeActionKind::QUICKFIX)) {
        return None;
    }
    let diagnostics = params.context.diagnostics;
    if diagnostics.is_empty() {
        return None;
    }

    let uri = params.text_document.uri;
    let actions = in_document(&state, &uri, move |cx| Some(quick_fixes(&cx, &diagnostics))).await?;
    let actions: Vec<_> = actions
        .into_iter()
        .map(CodeActionOrCommand::CodeAction)
        .collect();
    (!actions.is_empty()).then_some(actions)
}

/// Whether asking for `wanted` includes `kind` (`quickfix` includes
/// `quickfix.import`).
fn includes(wanted: &CodeActionKind, kind: &CodeActionKind) -> bool {
    let rest = kind.as_str().strip_prefix(wanted.as_str());
    rest.is_some_and(|rest| rest.is_empty() || rest.starts_with('.'))
}

pub fn quick_fixes(cx: &DocumentCx<'_>, diagnostics: &[Diagnostic]) -> Vec<CodeAction> {
    let mut actions = Vec::new();
    // Each requirement a type lacks is a diagnostic of its own; offer to add
    // them all in one go too.
    let mut stubs: Vec<(&Diagnostic, Fix)> = Vec::new();
    for diagnostic in diagnostics {
        let Some(code) = diag_code(diagnostic) else {
            continue;
        };
        let problem = Problem {
            code: code.into(),
            message: diagnostic.message.clone(),
            file: cx.file,
            range: cx.offset(diagnostic.range.start)..cx.offset(diagnostic.range.end),
        };
        for fix in fixes(cx.world, cx.root, &problem) {
            actions.extend(action(cx, &fix, &[diagnostic]));
            if code == "E454" {
                stubs.push((diagnostic, fix));
            }
        }
    }
    if stubs.len() > 1 {
        let (diagnostics, stubs): (Vec<_>, Vec<_>) = stubs.into_iter().unzip();
        let all = Fix {
            title: "Implement all missing methods".into(),
            edits: stubs.into_iter().flat_map(|f| f.edits).collect(),
            preferred: false,
        };
        actions.extend(action(cx, &all, &diagnostics));
    }
    actions
}

fn diag_code(diagnostic: &Diagnostic) -> Option<&str> {
    match diagnostic.code.as_ref()? {
        NumberOrString::String(code) => Some(code.as_str()),
        NumberOrString::Number(_) => None,
    }
}

/// `None` when an edit is to a file the client has no address for.
fn action(cx: &DocumentCx<'_>, fix: &Fix, diagnostics: &[&Diagnostic]) -> Option<CodeAction> {
    let mut changes: HashMap<Uri, Vec<TextEdit>> = HashMap::new();
    for edit in &fix.edits {
        let (uri, index) = document_of(cx.world, cx.sources, edit.file)?;
        changes.entry(uri).or_default().push(TextEdit {
            range: index.range_for(edit.range.start, edit.range.end),
            new_text: edit.new_text.clone(),
        });
    }
    Some(CodeAction {
        title: fix.title.clone(),
        kind: Some(CodeActionKind::QUICKFIX),
        diagnostics: Some(diagnostics.iter().map(|&d| d.clone()).collect()),
        edit: Some(WorkspaceEdit::new(changes)),
        is_preferred: Some(fix.preferred),
        ..Default::default()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_kind_includes_its_subkinds() {
        let import = CodeActionKind::new("quickfix.import");
        assert!(includes(
            &CodeActionKind::QUICKFIX,
            &CodeActionKind::QUICKFIX
        ));
        assert!(includes(&CodeActionKind::QUICKFIX, &import));
        assert!(!includes(&import, &CodeActionKind::QUICKFIX));
        assert!(!includes(
            &CodeActionKind::REFACTOR,
            &CodeActionKind::QUICKFIX
        ));
    }
}
