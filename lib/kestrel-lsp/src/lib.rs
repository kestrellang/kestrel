//! Kestrel language server.
//!
//! Speaks LSP over stdio (see `main.rs`). The `Backend` implements
//! `tower_lsp_server::LanguageServer`; per-feature logic lives in `handlers/`.
//!
//! See `docs/architecture.md` for how the pieces fit together.

pub mod compiler_worker;
pub mod convert;
pub mod documents;
pub mod handlers;
pub mod position;
pub mod project;
pub mod references;
pub mod request;
pub mod server;
pub mod sources;
pub mod syntax;
pub mod ty_format;
pub mod workspace;

pub use kestrel_ide::{names, semantic};

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use tokio::sync::{Mutex, mpsc};
use tower_lsp_server::jsonrpc::Result;
use tower_lsp_server::ls_types::*;
use tower_lsp_server::{Client, LanguageServer};

use crate::compiler_worker::CompilerHandle;
use crate::documents::OpenDoc;
use crate::server::{ClientFeatures, ServerState, SharedState};
use crate::workspace::Settings;

/// How long to wait after a keystroke before re-checking. The check itself is
/// cancelled by the next edit; this keeps half-typed words from flashing
/// errors.
const TYPING_PAUSE: Duration = Duration::from_millis(150);

/// Requests handled at once. The compiler answers them one at a time, but a
/// request that waits for it must not keep the next cancellation or edit from
/// being read.
pub const CONCURRENT_REQUESTS: usize = 64;

/// Why diagnostics are out of date.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Change {
    /// The user is typing: wait for a pause.
    Typing,
    /// Anything else: re-check at once.
    Settled,
}

pub struct Backend {
    client: Client,
    state: SharedState,
    changes: mpsc::UnboundedSender<Change>,
}

impl Backend {
    pub fn new(client: Client) -> Self {
        let reporter = client.clone();
        let runtime = tokio::runtime::Handle::current();
        let compiler = CompilerHandle::spawn_reporting(move |panic| {
            let client = reporter.clone();
            runtime.spawn(async move {
                let message = format!("Kestrel: the compiler crashed on a request: {panic}");
                client.log_message(MessageType::ERROR, message).await;
            });
        });
        let state: SharedState = Arc::new(Mutex::new(ServerState::new(compiler)));
        let (changes, changed) = mpsc::unbounded_channel();
        tokio::spawn(keep_diagnostics_fresh(
            state.clone(),
            client.clone(),
            changed,
        ));
        Self {
            client,
            state,
            changes,
        }
    }

    fn changed(&self, change: Change) {
        // Fails only once the refresh task is gone, at shutdown.
        let _ = self.changes.send(change);
    }

    /// Load everything under the workspace folders from disk, keeping the
    /// text of open documents.
    async fn load_workspace(&self) {
        let (roots, settings) = {
            let state = self.state.lock().await;
            (state.workspace_roots.clone(), state.settings.clone())
        };
        let load = move || workspace::load(&roots, &settings);
        let Ok(loaded) = tokio::task::spawn_blocking(load).await else {
            return;
        };

        {
            let mut state = self.state.lock().await;
            let open: Vec<_> = state
                .docs
                .keys()
                .filter_map(|path| Some((path.clone(), state.sources.file(path)?.clone())))
                .collect();
            state.sources.replace_all(loaded.files);
            for (path, file) in open {
                state.sources.set_text(path, file.index.text());
            }
        }

        for missing in loaded.missing {
            let message = format!(
                "Kestrel: registry dep {missing} not in flock cache. Run `flock build` to fetch."
            );
            self.client.log_message(MessageType::WARNING, message).await;
        }
    }

    /// Re-read files changed outside the editor. An open document's text is
    /// the client's to tell, so those are left alone.
    async fn reload_files(&self, changes: Vec<(PathBuf, FileChangeType)>) {
        let mut state = self.state.lock().await;
        for (path, change) in changes {
            let key = server::canonical_key(&path);
            if state.docs.contains_key(&key) {
                continue;
            }
            if change == FileChangeType::DELETED {
                state.sources.remove(&key);
            } else if let Ok(text) = std::fs::read_to_string(&path) {
                state.sources.set_text(key, text);
            }
        }
    }

    /// Take `settings` into use. Returns whether they differ from before.
    async fn configure(&self, settings: Settings) -> bool {
        let mut state = self.state.lock().await;
        let differs = state.settings != settings;
        state.settings = settings;
        differs
    }

    /// Ask the client to ask again for what it cached per document, after a
    /// change no document edit told it about.
    async fn refresh_client(&self) {
        let features = self.state.lock().await.client;
        // A client that answers with an error keeps its old results, which is
        // what it had anyway.
        if features.refreshes_diagnostics && features.pulls_diagnostics {
            let _ = self.client.workspace_diagnostic_refresh().await;
        }
        if features.refreshes_semantic_tokens {
            let _ = self.client.semantic_tokens_refresh().await;
        }
        if features.refreshes_inlay_hints {
            let _ = self.client.inlay_hint_refresh().await;
        }
    }

    /// Offer the type hierarchy. The protocol lets a server announce it from
    /// the start, but `ls-types` has no field for that, so without this no
    /// client knows to ask.
    async fn offer_type_hierarchy(&self) {
        if !self.state.lock().await.client.registers_type_hierarchy {
            return;
        }
        let registration = Registration {
            id: "kestrel/type-hierarchy".into(),
            method: "textDocument/prepareTypeHierarchy".into(),
            register_options: Some(serde_json::json!({
                "documentSelector": [{ "language": "kestrel" }]
            })),
        };
        // A client that refuses has no type hierarchy, as before.
        let _ = self.client.register_capability(vec![registration]).await;
    }

    /// The first load and check, with a progress bar where there is one.
    async fn start(&self) {
        let token = ProgressToken::String("kestrel/loading".into());
        let shows_progress = self.state.lock().await.client.work_done_progress
            && (self.client.create_work_done_progress(token.clone()))
                .await
                .is_ok();
        let progress = if shows_progress {
            let message = format!("{} files", self.state.lock().await.sources.len());
            let progress = self.client.progress(token, "Kestrel: checking workspace");
            Some(progress.with_message(message).begin().await)
        } else {
            None
        };
        handlers::diagnostics::refresh(self.state.clone(), self.client.clone()).await;
        if let Some(progress) = progress {
            progress.finish().await;
        }
    }
}

/// Re-check after every change. A change that arrives during a check abandons
/// it, which the compiler thread notices between two declarations.
async fn keep_diagnostics_fresh(
    state: SharedState,
    client: Client,
    mut changed: mpsc::UnboundedReceiver<Change>,
) {
    let mut change = changed.recv().await;
    while let Some(kind) = change {
        let refresh = async {
            if kind == Change::Typing {
                tokio::time::sleep(TYPING_PAUSE).await;
            }
            handlers::diagnostics::refresh(state.clone(), client.clone()).await;
        };
        change = tokio::select! {
            newer = changed.recv() => newer,
            () = refresh => changed.recv().await,
        };
    }
}

fn client_features(capabilities: &ClientCapabilities) -> ClientFeatures {
    let text = capabilities.text_document.as_ref();
    let workspace = capabilities.workspace.as_ref();
    let window = capabilities.window.as_ref();
    ClientFeatures {
        pulls_diagnostics: text.is_some_and(|t| t.diagnostic.is_some()),
        refreshes_diagnostics: workspace
            .and_then(|w| w.diagnostics.as_ref()?.refresh_support)
            .unwrap_or(false),
        refreshes_semantic_tokens: workspace
            .and_then(|w| w.semantic_tokens.as_ref()?.refresh_support)
            .unwrap_or(false),
        refreshes_inlay_hints: workspace
            .and_then(|w| w.inlay_hint.as_ref()?.refresh_support)
            .unwrap_or(false),
        work_done_progress: window.and_then(|w| w.work_done_progress).unwrap_or(false),
        configuration: workspace.and_then(|w| w.configuration).unwrap_or(false),
        snippets: text
            .and_then(|t| {
                t.completion
                    .as_ref()?
                    .completion_item
                    .as_ref()?
                    .snippet_support
            })
            .unwrap_or(false),
        registers_type_hierarchy: text
            .and_then(|t| t.type_hierarchy?.dynamic_registration)
            .unwrap_or(false),
    }
}

impl LanguageServer for Backend {
    async fn initialize(&self, params: InitializeParams) -> Result<InitializeResult> {
        let settings = params.initialization_options.as_ref();
        self.configure(settings.map(Settings::from_json).unwrap_or_default())
            .await;

        #[allow(deprecated)] // older clients send only `rootUri`
        let root = params.root_uri;
        let folders = match params.workspace_folders {
            Some(folders) => folders.into_iter().map(|folder| folder.uri).collect(),
            None => root.into_iter().collect::<Vec<_>>(),
        };
        {
            let mut state = self.state.lock().await;
            state.client = client_features(&params.capabilities);
            state.workspace_roots = folders
                .iter()
                .filter_map(server::file_path)
                .map(|root| root.canonicalize().unwrap_or(root))
                .collect();
        }
        if !folders.is_empty() {
            self.load_workspace().await;
        }

        Ok(InitializeResult {
            server_info: Some(ServerInfo {
                name: "kestrel-lsp".into(),
                version: Some(env!("CARGO_PKG_VERSION").into()),
            }),
            offset_encoding: None,
            capabilities: ServerCapabilities {
                text_document_sync: Some(TextDocumentSyncCapability::Kind(
                    TextDocumentSyncKind::FULL,
                )),
                diagnostic_provider: Some(DiagnosticServerCapabilities::Options(
                    DiagnosticOptions {
                        identifier: Some("kestrel".into()),
                        inter_file_dependencies: true,
                        // The rest of the workspace is pushed.
                        workspace_diagnostics: false,
                        ..Default::default()
                    },
                )),
                hover_provider: Some(HoverProviderCapability::Simple(true)),
                definition_provider: Some(OneOf::Left(true)),
                type_definition_provider: Some(TypeDefinitionProviderCapability::Simple(true)),
                implementation_provider: Some(ImplementationProviderCapability::Simple(true)),
                document_formatting_provider: Some(OneOf::Left(true)),
                document_range_formatting_provider: Some(OneOf::Left(true)),
                folding_range_provider: Some(FoldingRangeProviderCapability::Simple(true)),
                selection_range_provider: Some(SelectionRangeProviderCapability::Simple(true)),
                document_link_provider: Some(DocumentLinkOptions {
                    resolve_provider: Some(false),
                    work_done_progress_options: Default::default(),
                }),
                completion_provider: Some(CompletionOptions {
                    trigger_characters: Some(vec![".".into(), "@".into()]),
                    ..Default::default()
                }),
                references_provider: Some(OneOf::Left(true)),
                document_symbol_provider: Some(OneOf::Left(true)),
                rename_provider: Some(OneOf::Right(RenameOptions {
                    prepare_provider: Some(true),
                    work_done_progress_options: Default::default(),
                })),
                code_action_provider: Some(CodeActionProviderCapability::Simple(true)),
                code_lens_provider: Some(CodeLensOptions {
                    resolve_provider: Some(false),
                }),
                signature_help_provider: Some(SignatureHelpOptions {
                    trigger_characters: Some(vec!["(".into(), ",".into()]),
                    retrigger_characters: None,
                    work_done_progress_options: Default::default(),
                }),
                document_highlight_provider: Some(OneOf::Left(true)),
                workspace: Some(WorkspaceServerCapabilities {
                    workspace_folders: Some(WorkspaceFoldersServerCapabilities {
                        supported: Some(true),
                        change_notifications: Some(OneOf::Left(true)),
                    }),
                    file_operations: None,
                }),
                workspace_symbol_provider: Some(OneOf::Left(true)),
                call_hierarchy_provider: Some(CallHierarchyServerCapability::Simple(true)),
                inlay_hint_provider: Some(OneOf::Left(true)),
                semantic_tokens_provider: Some(
                    SemanticTokensServerCapabilities::SemanticTokensOptions(
                        SemanticTokensOptions {
                            legend: SemanticTokensLegend {
                                token_types: handlers::semantic_tokens::TYPES.to_vec(),
                                token_modifiers: handlers::semantic_tokens::MODIFIERS.to_vec(),
                            },
                            full: Some(SemanticTokensFullOptions::Bool(true)),
                            range: None,
                            ..Default::default()
                        },
                    ),
                ),
                ..Default::default()
            },
        })
    }

    async fn hover(&self, params: HoverParams) -> Result<Option<Hover>> {
        Ok(handlers::hover::handle(self.state.clone(), params).await)
    }

    async fn goto_definition(
        &self,
        params: GotoDefinitionParams,
    ) -> Result<Option<GotoDefinitionResponse>> {
        Ok(handlers::definition::handle(self.state.clone(), params).await)
    }

    async fn goto_type_definition(
        &self,
        params: GotoDefinitionParams,
    ) -> Result<Option<GotoDefinitionResponse>> {
        Ok(handlers::type_definition::handle(self.state.clone(), params).await)
    }

    async fn goto_implementation(
        &self,
        params: GotoDefinitionParams,
    ) -> Result<Option<GotoDefinitionResponse>> {
        Ok(handlers::implementation::handle(self.state.clone(), params).await)
    }

    async fn formatting(&self, params: DocumentFormattingParams) -> Result<Option<Vec<TextEdit>>> {
        let uri = params.text_document.uri;
        Ok(handlers::formatting::handle(self.state.clone(), uri, None).await)
    }

    async fn range_formatting(
        &self,
        params: DocumentRangeFormattingParams,
    ) -> Result<Option<Vec<TextEdit>>> {
        let uri = params.text_document.uri;
        Ok(handlers::formatting::handle(self.state.clone(), uri, Some(params.range)).await)
    }

    async fn folding_range(&self, params: FoldingRangeParams) -> Result<Option<Vec<FoldingRange>>> {
        Ok(handlers::folding::handle(self.state.clone(), params).await)
    }

    async fn selection_range(
        &self,
        params: SelectionRangeParams,
    ) -> Result<Option<Vec<SelectionRange>>> {
        Ok(handlers::selection::handle(self.state.clone(), params).await)
    }

    async fn document_link(&self, params: DocumentLinkParams) -> Result<Option<Vec<DocumentLink>>> {
        Ok(handlers::document_links::handle(self.state.clone(), params).await)
    }

    async fn semantic_tokens_full(
        &self,
        params: SemanticTokensParams,
    ) -> Result<Option<SemanticTokensResult>> {
        Ok(handlers::semantic_tokens::handle(self.state.clone(), params).await)
    }

    async fn completion(&self, params: CompletionParams) -> Result<Option<CompletionResponse>> {
        Ok(handlers::completion::handle(self.state.clone(), params).await)
    }

    async fn references(&self, params: ReferenceParams) -> Result<Option<Vec<Location>>> {
        Ok(handlers::references::handle(self.state.clone(), params).await)
    }

    async fn document_highlight(
        &self,
        params: DocumentHighlightParams,
    ) -> Result<Option<Vec<DocumentHighlight>>> {
        Ok(handlers::document_highlight::handle(self.state.clone(), params).await)
    }

    async fn document_symbol(
        &self,
        params: DocumentSymbolParams,
    ) -> Result<Option<DocumentSymbolResponse>> {
        Ok(handlers::document_symbols::handle(self.state.clone(), params).await)
    }

    async fn prepare_rename(
        &self,
        params: TextDocumentPositionParams,
    ) -> Result<Option<PrepareRenameResponse>> {
        handlers::rename::prepare(self.state.clone(), params).await
    }

    async fn rename(&self, params: RenameParams) -> Result<Option<WorkspaceEdit>> {
        handlers::rename::rename(self.state.clone(), params).await
    }

    async fn code_action(&self, params: CodeActionParams) -> Result<Option<CodeActionResponse>> {
        Ok(handlers::code_actions::handle(self.state.clone(), params).await)
    }

    async fn code_lens(&self, params: CodeLensParams) -> Result<Option<Vec<CodeLens>>> {
        Ok(handlers::code_lens::handle(self.state.clone(), params).await)
    }

    async fn signature_help(&self, params: SignatureHelpParams) -> Result<Option<SignatureHelp>> {
        Ok(handlers::signature_help::handle(self.state.clone(), params).await)
    }

    async fn inlay_hint(&self, params: InlayHintParams) -> Result<Option<Vec<InlayHint>>> {
        Ok(handlers::inlay_hints::handle(self.state.clone(), params).await)
    }

    async fn symbol(
        &self,
        params: WorkspaceSymbolParams,
    ) -> Result<Option<WorkspaceSymbolResponse>> {
        let found = handlers::workspace_symbols::handle(self.state.clone(), params).await;
        Ok(found.map(WorkspaceSymbolResponse::Flat))
    }

    async fn prepare_call_hierarchy(
        &self,
        params: CallHierarchyPrepareParams,
    ) -> Result<Option<Vec<CallHierarchyItem>>> {
        Ok(handlers::call_hierarchy::prepare(self.state.clone(), params).await)
    }

    async fn incoming_calls(
        &self,
        params: CallHierarchyIncomingCallsParams,
    ) -> Result<Option<Vec<CallHierarchyIncomingCall>>> {
        Ok(handlers::call_hierarchy::incoming(self.state.clone(), params).await)
    }

    async fn outgoing_calls(
        &self,
        params: CallHierarchyOutgoingCallsParams,
    ) -> Result<Option<Vec<CallHierarchyOutgoingCall>>> {
        Ok(handlers::call_hierarchy::outgoing(self.state.clone(), params).await)
    }

    async fn prepare_type_hierarchy(
        &self,
        params: TypeHierarchyPrepareParams,
    ) -> Result<Option<Vec<TypeHierarchyItem>>> {
        Ok(handlers::type_hierarchy::prepare(self.state.clone(), params).await)
    }

    async fn supertypes(
        &self,
        params: TypeHierarchySupertypesParams,
    ) -> Result<Option<Vec<TypeHierarchyItem>>> {
        Ok(handlers::type_hierarchy::supertypes(self.state.clone(), params).await)
    }

    async fn subtypes(
        &self,
        params: TypeHierarchySubtypesParams,
    ) -> Result<Option<Vec<TypeHierarchyItem>>> {
        Ok(handlers::type_hierarchy::subtypes(self.state.clone(), params).await)
    }

    async fn diagnostic(
        &self,
        params: DocumentDiagnosticParams,
    ) -> Result<DocumentDiagnosticReportResult> {
        let items = handlers::diagnostics::pull(self.state.clone(), params).await;
        let report = RelatedFullDocumentDiagnosticReport {
            related_documents: None,
            full_document_diagnostic_report: FullDocumentDiagnosticReport {
                result_id: None,
                items,
            },
        };
        Ok(DocumentDiagnosticReport::from(report).into())
    }

    async fn initialized(&self, _: InitializedParams) {
        self.client
            .log_message(MessageType::INFO, "kestrel-lsp ready")
            .await;
        self.offer_type_hierarchy().await;
        self.start().await;
        // Whatever changed meanwhile made that check give up.
        self.changed(Change::Settled);
    }

    async fn shutdown(&self) -> Result<()> {
        Ok(())
    }

    async fn did_open(&self, params: DidOpenTextDocumentParams) {
        let TextDocumentItem {
            uri, version, text, ..
        } = params.text_document;
        let key = server::url_to_path(&uri);
        {
            let mut state = self.state.lock().await;
            state.sources.set_text(key.clone(), text);
            state.docs.insert(key, OpenDoc { uri, version });
        }
        self.changed(Change::Settled);
    }

    async fn did_change(&self, params: DidChangeTextDocumentParams) {
        let VersionedTextDocumentIdentifier { uri, version } = params.text_document;
        // We advertise FULL sync, so the last change is the entire new buffer.
        let Some(change) = params.content_changes.into_iter().next_back() else {
            return;
        };
        let key = server::url_to_path(&uri);
        {
            let mut state = self.state.lock().await;
            state.sources.set_text(key.clone(), change.text);
            state.docs.insert(key, OpenDoc { uri, version });
        }
        self.changed(Change::Typing);
    }

    async fn did_close(&self, params: DidCloseTextDocumentParams) {
        let uri = params.text_document.uri;
        let key = server::url_to_path(&uri);
        {
            let mut state = self.state.lock().await;
            state.docs.remove(&key);
            // A file's text stays, so other files can still resolve it. A
            // buffer that was never a file is gone.
            if server::file_path(&uri).is_none() {
                state.sources.remove(&key);
            }
        }
        self.changed(Change::Settled);
    }

    async fn did_save(&self, _: DidSaveTextDocumentParams) {
        self.changed(Change::Settled);
    }

    async fn did_change_configuration(&self, params: DidChangeConfigurationParams) {
        // The settings come with the notification, or, in the newer style, the
        // notification only says to go and ask.
        let mut settings = params.settings.get("kestrel").cloned();
        if settings.is_none() && self.state.lock().await.client.configuration {
            let item = ConfigurationItem {
                scope_uri: None,
                section: Some("kestrel".into()),
            };
            let answer = self.client.configuration(vec![item]).await;
            settings = answer.ok().and_then(|items| items.into_iter().next());
        }
        let Some(settings) = settings.filter(serde_json::Value::is_object) else {
            return;
        };
        if self.configure(Settings::from_json(&settings)).await {
            self.load_workspace().await;
            self.changed(Change::Settled);
            self.refresh_client().await;
        }
    }

    async fn did_change_workspace_folders(&self, params: DidChangeWorkspaceFoldersParams) {
        let paths = |folders: Vec<WorkspaceFolder>| -> Vec<PathBuf> {
            let paths = folders.iter().filter_map(|f| server::file_path(&f.uri));
            paths.map(|p| p.canonicalize().unwrap_or(p)).collect()
        };
        let removed = paths(params.event.removed);
        {
            let mut state = self.state.lock().await;
            state.workspace_roots.retain(|root| !removed.contains(root));
            state.workspace_roots.extend(paths(params.event.added));
        }
        self.load_workspace().await;
        self.changed(Change::Settled);
        self.refresh_client().await;
    }

    async fn did_change_watched_files(&self, params: DidChangeWatchedFilesParams) {
        // The extension watches flock.toml / flock.lock / *.ks. A manifest
        // changes which files there are, so it means loading them all again;
        // for a `.ks` file, re-reading that one is enough (a git checkout, a
        // formatter run outside the editor).
        let changes: Vec<(PathBuf, FileChangeType)> = params
            .changes
            .iter()
            .filter_map(|event| Some((server::file_path(&event.uri)?, event.typ)))
            .collect();
        let is_manifest =
            |path: &PathBuf| path.ends_with("flock.toml") || path.ends_with("flock.lock");
        if changes.iter().any(|(path, _)| is_manifest(path)) {
            self.load_workspace().await;
        } else {
            let sources = changes
                .into_iter()
                .filter(|(path, _)| path.extension().is_some_and(|ext| ext == "ks"));
            self.reload_files(sources.collect()).await;
        }
        self.changed(Change::Settled);
        self.refresh_client().await;
    }
}
