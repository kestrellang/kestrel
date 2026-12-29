//! What every document request starts with: find the file, snapshot the
//! sources, and run on the compiler's thread. Handlers write only the part
//! that differs.

use std::sync::Arc;

use kestrel_ast_builder::FilePath;
use kestrel_compiler::Compiler;
use kestrel_hecs::{Entity, World};
use kestrel_span::Span;
use tower_lsp_server::ls_types::{Location, Position, Uri};

use crate::position::LineIndex;
use crate::semantic;
use crate::server::{SharedState, path_to_url, url_to_path};
use crate::sources::Sources;

/// The program a request answers from.
#[derive(Clone, Copy)]
pub struct ProgramCx<'a> {
    pub compiler: &'a Compiler,
    pub world: &'a World,
    pub root: Entity,
    pub sources: &'a Sources,
}

/// One document of it.
#[derive(Clone, Copy)]
pub struct DocumentCx<'a> {
    pub program: ProgramCx<'a>,
    pub compiler: &'a Compiler,
    pub world: &'a World,
    pub root: Entity,
    pub sources: &'a Sources,
    /// The document's compiler key.
    pub path: &'a str,
    pub file: Entity,
    pub line_index: &'a Arc<LineIndex>,
}

impl DocumentCx<'_> {
    pub fn offset(&self, position: Position) -> usize {
        self.line_index.position_to_offset(position)
    }
}

/// Where a compiled file is and how to turn its offsets into positions.
/// `None` for a file with no text of its own (what `@derive` generated).
pub fn document_of<'a>(
    world: &World,
    sources: &'a Sources,
    file: Entity,
) -> Option<(Uri, &'a Arc<LineIndex>)> {
    let path = &world.get::<FilePath>(file)?.0;
    Some((path_to_url(path)?, sources.get(path)?))
}

/// The client's address for `span` of `file`.
pub fn location(world: &World, sources: &Sources, file: Entity, span: &Span) -> Option<Location> {
    let (uri, index) = document_of(world, sources, file)?;
    Some(Location {
        uri,
        range: index.range_for(span.start, span.end),
    })
}

/// Run `f` on the program as it is now. `None` when the worker is gone, `f`
/// panicked, or `f` found no answer.
pub async fn in_program<R: Send + 'static>(
    state: &SharedState,
    f: impl FnOnce(ProgramCx<'_>) -> Option<R> + Send + 'static,
) -> Option<R> {
    let (handle, sources) = {
        let state = state.lock().await;
        (state.compiler_handle.clone(), state.sources.clone())
    };
    let snapshot = sources.clone();
    handle
        .with_compiler(sources, move |compiler| {
            f(ProgramCx {
                compiler,
                world: compiler.world(),
                root: compiler.root(),
                sources: &snapshot,
            })
        })
        .await
        .flatten()
}

/// [`in_program`], for a request about one document. `None` for a document
/// the server has no text for.
pub async fn in_document<R: Send + 'static>(
    state: &SharedState,
    uri: &Uri,
    f: impl FnOnce(DocumentCx<'_>) -> Option<R> + Send + 'static,
) -> Option<R> {
    let path = url_to_path(uri);
    in_program(state, move |program| {
        let ProgramCx {
            compiler,
            world,
            root,
            sources,
        } = program;
        f(DocumentCx {
            program,
            compiler,
            world,
            root,
            sources,
            path: &path,
            file: semantic::file_entity_for_path(compiler, &path)?,
            line_index: sources.get(&path)?,
        })
    })
    .await
}
