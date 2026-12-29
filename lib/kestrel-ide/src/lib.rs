//! What a position in a program means, and how to fix what is wrong there.
//!
//! The language server and the command line ask the same questions ("what does
//! this name refer to?", "how would this error be fixed?"), so the answers
//! live here, free of any editor protocol.
//!
//! See `docs/architecture.md`.

pub mod calls;
pub mod fixes;
pub mod implementations;
pub mod imports;
pub mod names;
pub mod semantic;
