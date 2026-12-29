//! Stdio entry point. The VSCode extension spawns this binary and pipes
//! LSP JSON-RPC over stdin/stdout.

use kestrel_lsp::{Backend, CONCURRENT_REQUESTS};
use tower_lsp_server::{LspService, Server};

#[tokio::main]
async fn main() {
    let stdin = tokio::io::stdin();
    let stdout = tokio::io::stdout();

    let (service, socket) = LspService::new(Backend::new);
    Server::new(stdin, stdout, socket)
        .concurrency_level(CONCURRENT_REQUESTS)
        .serve(service)
        .await;
}
