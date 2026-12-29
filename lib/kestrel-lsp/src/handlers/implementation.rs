//! `textDocument/implementation`: from a protocol or a requirement to what
//! implements it; see [`implementations`].

use kestrel_ide::implementations::implementations;
use tower_lsp_server::ls_types::{GotoDefinitionParams, GotoDefinitionResponse};

use crate::references::declaration_site;
use crate::request::{in_document, location};
use crate::semantic::{Target, target_at};
use crate::server::SharedState;

pub async fn handle(
    state: SharedState,
    params: GotoDefinitionParams,
) -> Option<GotoDefinitionResponse> {
    let uri = params.text_document_position_params.text_document.uri;
    let pos = params.text_document_position_params.position;

    in_document(&state, &uri, move |cx| {
        let Target::Entity(entity) = target_at(cx.world, cx.root, cx.file, cx.offset(pos))? else {
            return None;
        };
        let mut places: Vec<_> = implementations(cx.world, cx.root, entity)
            .into_iter()
            .filter_map(|e| declaration_site(cx.world, cx.root, &Target::Entity(e)))
            .filter_map(|site| location(cx.world, cx.sources, site.file, &site.span))
            .collect();
        places.sort_by(|a, b| {
            let key = |l: &tower_lsp_server::ls_types::Location| {
                (l.uri.as_str().to_string(), l.range.start)
            };
            key(a).cmp(&key(b))
        });
        Some(GotoDefinitionResponse::Array(places))
    })
    .await
}
