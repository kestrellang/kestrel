//! `textDocument/documentLink`: the module path of an `import` opens the
//! file that declares the module.

use kestrel_ast_builder::FilePath;
use kestrel_hecs::Entity;
use kestrel_syntax_tree::{SyntaxKind as K, SyntaxToken};
use tower_lsp_server::ls_types::{DocumentLink, DocumentLinkParams};

use crate::names::{FileNames, module_of_file};
use crate::request::{DocumentCx, document_of, in_document};
use crate::semantic::Target;
use crate::server::SharedState;

pub async fn handle(state: SharedState, params: DocumentLinkParams) -> Option<Vec<DocumentLink>> {
    in_document(&state, &params.text_document.uri, |cx| Some(links(cx))).await
}

fn links(cx: DocumentCx<'_>) -> Vec<DocumentLink> {
    let Some(names) = FileNames::new(cx.world, cx.root, cx.file) else {
        return Vec::new();
    };
    let paths = names
        .syntax()
        .children()
        .filter(|n| n.kind() == K::ImportDeclaration)
        .filter_map(|import| import.children().find(|n| n.kind() == K::ModulePath));
    paths
        .filter_map(|path| {
            let words: Vec<SyntaxToken> = path
                .descendants_with_tokens()
                .filter_map(|e| e.into_token())
                .filter(|t| t.kind() == K::Identifier)
                .collect();
            let (first, last) = (words.first()?, words.last()?);
            let Target::Entity(module) = names.target_at(last.text_range().start().into())? else {
                return None;
            };
            let file = file_of_module(cx, module, last.text())?;
            let (uri, _) = document_of(cx.world, cx.sources, file)?;
            let start = usize::from(first.text_range().start());
            Some(DocumentLink {
                range: cx
                    .line_index
                    .range_for(start, last.text_range().end().into()),
                target: Some(uri),
                tooltip: Some(format!("Open {}", path.text().to_string().trim())),
                data: None,
            })
        })
        .collect()
}

/// The file to open for `module`. A module may be spread over several: the
/// one named after it (`array.ks`, or `mod.ks` in its folder) if there is
/// one, else the first by path.
fn file_of_module(cx: DocumentCx<'_>, module: Entity, name: &str) -> Option<Entity> {
    let is_named_after = |path: &str| {
        let stem = std::path::Path::new(path).file_stem();
        stem.is_some_and(|stem| stem == name || stem == "mod")
    };
    cx.world
        .iter_component::<FilePath>()
        .filter(|(file, _)| module_of_file(cx.world, cx.root, *file) == Some(module))
        .min_by_key(|(_, path)| (!is_named_after(&path.0), path.0.clone()))
        .map(|(file, _)| file)
}
