//! From a checked front end to MIR and a linked binary.
//!
//! Behind the `codegen` feature (on by default) because it is the only part
//! of this crate that needs MIR, Cranelift and LLVM. The language server and
//! `kestrel-doc` stop at the front end and build without it.

use std::path::Path;

use kestrel_hecs::Entity;
use kestrel_reporting::Severity;

use crate::{Compiler, diagnostic};

impl Compiler {
    // ================================================================
    // MIR (OSSA) pipeline
    // ================================================================

    /// Lower to MIR (OSSA), run the pass pipeline, and verify.
    #[allow(clippy::result_large_err)]
    /// Raw MIR lowering with NO pass pipeline or verification — for
    /// inspecting lowering output even when other functions fail to verify.
    pub fn lower_to_mir_raw(&self) -> kestrel_mir::MirModule {
        kestrel_mir_lower::lower_module(self.world(), self.root())
    }

    pub fn lower_to_mir(
        &self,
    ) -> Result<kestrel_mir::MirModule, kestrel_codegen_cranelift::CodegenError> {
        let mut mir = kestrel_mir_lower::lower_module(self.world(), self.root());
        let mut next_entity = self.world().entity_count() as u32;
        let errors = kestrel_mir::passes::run_pipeline(&mut mir, &self.target, &mut next_entity);
        if !errors.is_empty() {
            let ctx = self.world().query_context();
            // Cascade suppression: a coded user error (escape check) makes the
            // module invalid, and the ownership ICEs that follow from lowering
            // an invalid ret_borrow body are noise — report only the coded
            // ones. Uncoded errors alone are real ICEs and surface as such.
            let has_coded = errors.iter().any(|e| e.diag.is_some());
            let reported: Vec<_> = errors
                .iter()
                .filter(|e| !has_coded || e.diag.is_some())
                .collect();
            for error in &reported {
                ctx.accumulate(diagnostic::mir_verify_error_to_diagnostic(
                    error,
                    self.world(),
                ));
            }
            // Coded errors are ordinary user diagnostics (escape check); only
            // uncoded ones are internal verify failures. Count what was shown.
            let msg = if has_coded {
                format!("compilation failed with {} error(s)", reported.len())
            } else {
                format!("OSSA verification failed with {} error(s)", reported.len())
            };
            return Err(kestrel_codegen_cranelift::CodegenError::Unsupported(msg));
        }
        Ok(mir)
    }

    /// Best-effort lowering to a PRE-MONO `Stage` for inspection (`kestrel dump
    /// mir -s <stage>`). Runs passes up to `stop`; runs verify only at
    /// `Stage::Verify`. Returns the module plus any verify errors (empty unless
    /// `stop == Verify`). Never aborts.
    ///
    /// It does **not** accumulate the *verify* errors it returns — the caller
    /// decides how to surface those. It does not follow that nothing is
    /// accumulated: `lower_module` deposits its own coded diagnostics (the
    /// move-out-of-borrow E503 backstop, E497) straight into the context, so a
    /// caller must still flush the accumulator (F18).
    pub fn lower_to_mir_stage(
        &self,
        stop: kestrel_mir::passes::Stage,
    ) -> (
        kestrel_mir::MirModule,
        Vec<kestrel_mir::verify::VerifyError>,
    ) {
        debug_assert!(stop.is_pre_mono());
        let mut mir = kestrel_mir_lower::lower_module(self.world(), self.root());
        let mut next_entity = self.world().entity_count() as u32;
        let errors =
            kestrel_mir::passes::run_pipeline_until(&mut mir, &self.target, &mut next_entity, stop);
        (mir, errors)
    }

    /// A failed build must not emit an object or binary. MIR lowering can
    /// accumulate hard errors directly to the diagnostic context — e.g. the
    /// move-out-of-borrow `E503` backstop in `kestrel-mir-lower` — while still
    /// returning a structurally-complete `MirModule` (`lower_to_mir` returns
    /// `Ok`). Those must gate codegen exactly like a front-end error; otherwise
    /// the binary is written and `rc=1` only lands *after* it is on disk (#152).
    /// On the CLI driver's main build path the pre-codegen gate (`src/main.rs`)
    /// already returned before reaching here if a front-end error existed, so
    /// the only error-severity diagnostics present came from lowering. Other
    /// callers (test harness, library embedders) have no such gate, so a
    /// pre-existing error would also be counted here — which is conservative:
    /// it only ever *tightens* (refuses to emit a binary), never relaxes. Lives
    /// on the codegen path only — `dump mir` / the test harness still inspect a
    /// module that lowered with errors.
    #[allow(clippy::result_large_err)]
    fn ensure_no_lowering_errors(&self) -> Result<(), kestrel_codegen_cranelift::CodegenError> {
        let errors = self
            .diagnostics()
            .iter()
            .filter(|d| d.severity >= Severity::Error)
            .count();
        if errors > 0 {
            return Err(kestrel_codegen_cranelift::CodegenError::Unsupported(
                format!("compilation failed with {errors} error(s)"),
            ));
        }
        Ok(())
    }

    /// Lower to MIR, monomorphize, expand, compile, and link to an executable.
    #[allow(clippy::result_large_err)]
    pub fn compile_and_link(
        &self,
        output_path: &Path,
        options: &kestrel_codegen_cranelift::CodegenOptions,
    ) -> Result<(), kestrel_codegen_cranelift::CodegenError> {
        let mir = self.lower_to_mir()?;
        self.ensure_no_lowering_errors()?;
        let mono = self.monomorphize_mir(mir)?;
        kestrel_codegen_cranelift::compile_and_link(&mono, &self.target, options, output_path)
    }

    /// Same as [`Self::compile_and_link`] but uses the LLVM backend. Reuses the
    /// shared lower -> monomorphize pipeline (whose errors are mapped into the
    /// LLVM backend's error type) and hands the `MonoModule` to the LLVM codegen.
    #[allow(clippy::result_large_err)]
    pub fn compile_and_link_llvm(
        &self,
        output_path: &Path,
        options: &kestrel_codegen_llvm::CodegenOptions,
    ) -> Result<(), kestrel_codegen_llvm::CodegenError> {
        let to_llvm = shared_pipeline_error_to_llvm;
        let mir = self.lower_to_mir().map_err(to_llvm)?;
        self.ensure_no_lowering_errors().map_err(to_llvm)?;
        let mono = self.monomorphize_mir(mir).map_err(to_llvm)?;
        kestrel_codegen_llvm::compile_and_link(&mono, &self.target, options, output_path)
    }

    /// Warnings found after monomorphization by the most recent build
    /// (currently E508 `observable_drop_unmarked`).
    pub fn mono_warnings(&self) -> Vec<codespan_reporting::diagnostic::Diagnostic<usize>> {
        self.mono_warnings
            .lock()
            .map(|w| w.clone())
            .unwrap_or_default()
    }

    /// E508: a `Cloneable` type whose deinit reaches an observable extern but
    /// is not `@observabledrop`. Replaces the previous build's warnings.
    fn record_mono_warnings(&self, mono: &kestrel_mir::mono::MonoModule) {
        use codespan_reporting::diagnostic::{Diagnostic, Label};
        let name = |e: Entity| {
            self.world
                .get::<kestrel_ast_builder::Name>(e)
                .map(|n| n.0.clone())
                .unwrap_or_default()
        };
        let warnings =
            kestrel_mir::passes::copy_lifetime::unmarked_observable_drops(mono)
                .into_iter()
                .filter_map(|f| {
                    let span = self
                        .world
                        .get::<kestrel_ast_builder::DeclSpan>(f.type_entity)?
                        .0
                        .clone();
                    // Name the first source-level function on the path (the
                    // deinit's direct callee may be a synthesized helper).
                    let type_name = name(f.type_entity);
                    let callee = f
                        .path
                        .iter()
                        .map(|e| name(*e))
                        .find(|n| !n.is_empty())
                        .unwrap_or_else(|| f.symbol.clone());
                    let notes = if callee == f.symbol {
                        vec![]
                    } else {
                        vec![format!(
                            "`{callee}` reaches the external function `{}`",
                            f.symbol
                        )]
                    };
                    Some(
                    Diagnostic::warning()
                        .with_code("E508")
                        .with_message(format!(
                            "`Cloneable` type `{type_name}` has a `deinit` that calls `{callee}`; \
                             mark it `@observabledrop` so its copies are not dropped early"
                        ))
                        .with_labels(vec![Label::primary(span.file_id, span.range()).with_message(
                            "copies of this type may be dropped before the end of their scope",
                        )])
                        .with_notes(notes),
                )
                })
                .collect();
        if let Ok(mut slot) = self.mono_warnings.lock() {
            *slot = warnings;
        }
    }

    #[allow(clippy::result_large_err)]
    pub fn monomorphize_mir(
        &self,
        mir: kestrel_mir::MirModule,
    ) -> Result<kestrel_mir::mono::MonoModule, kestrel_codegen_cranelift::CodegenError> {
        let generic_functions = mir.functions.clone();

        let mut mono = kestrel_mir::mono::monomorphize(mir, &self.target).map_err(|errs| {
            let detail = errs
                .iter()
                .map(|e| e.to_string())
                .collect::<Vec<_>>()
                .join("; ");
            kestrel_codegen_cranelift::CodegenError::Unsupported(format!(
                "monomorphization failed with {} error(s): {detail}",
                errs.len(),
            ))
        })?;

        // Collapse conservative copy+destroy pairs into moves before expand turns
        // CopyValue/DestroyValue into real clone()/drop calls. The lowering copies
        // every @owned value (emit_value_use) by design and defers cleanup to here.
        kestrel_mir::passes::copy_propagation::eliminate_redundant_copies(&mut mono);
        // Cross-block twin: collapse a copy whose operand is threaded by a jump
        // into a single-predecessor block that only drops it (the block-local
        // pass bails because the operand is used in the terminator). Fixes the
        // mono-dependent `consuming` value cloned-then-double-dropped class
        // (#127: array literals via `RcBox.init`).
        kestrel_mir::passes::copy_propagation::eliminate_cross_block_copies(&mut mono);
        // Keep implicit copies from holding COW storage shared: move at last
        // use, drop at last read, or read through a borrow instead.
        kestrel_mir::passes::copy_lifetime::run(&mut mono);
        self.record_mono_warnings(&mono);
        // Recover zero-copy aggregate moves: flip provably-safe Takes to aliasing
        // before expand/codegen turn them into memcpys (#219).
        kestrel_mir::passes::copy_propagation::mark_independent_takes(&mut mono);

        // The ownership walk again, now that copyability is CONCRETE, but BEFORE
        // expand_destroy_copy. The ordering is load-bearing: expand removes and
        // remaps DestroyValue, so afterwards the walk's leak check ("every
        // @owned value must be consumed") is no longer true of well-formed IR —
        // running it after expand reports ~34k false positives on hello world.
        // Here the types are concrete and the destroys are still intact.
        //
        // Diagnostic only; no-op unless KESTREL_VERIFY_FLOW_MONO is set. Walks
        // every INSTANTIATION, so it stays opt-in rather than riding the
        // pre-mono default.
        let _mono_flow = kestrel_mir::verify::verify_mono_flow(&mono);

        kestrel_mir::mono::expand::expand_destroy_copy(&mut mono, &generic_functions);

        // Diagnostic only; no-op unless KESTREL_DEBUG=audit-dup.
        kestrel_mir::mono::audit::run_audit(&mono);

        let mono_verify = kestrel_mir::mono::verify::verify_mono(&mono);
        if !mono_verify.is_ok() {
            let ctx = self.world().query_context();
            for error in &mono_verify.errors {
                ctx.accumulate(diagnostic::mir_mono_verify_error_to_diagnostic(
                    error,
                    &mono,
                    self.world(),
                ));
            }
            return Err(kestrel_codegen_cranelift::CodegenError::Unsupported(
                format!(
                    "post-mono verification failed with {} error(s)",
                    mono_verify.errors.len()
                ),
            ));
        }

        Ok(mono)
    }

    /// Run monomorphization up to a POST-MONO `Stage` for inspection (`kestrel
    /// dump mir -s {mono,copy-prop,expand}`). Best-effort: returns the module
    /// plus any `verify_mono` errors (populated only at `Stage::Expand`, where
    /// verification runs). The only hard failure is `mono::monomorphize` itself
    /// — there'd be no module to show. Mirrors [`Self::monomorphize_mir`] but
    /// stops early and does not abort on post-mono verify errors.
    #[allow(clippy::result_large_err)]
    pub fn monomorphize_mir_until(
        &self,
        mir: kestrel_mir::MirModule,
        stop: kestrel_mir::passes::Stage,
    ) -> Result<
        (
            kestrel_mir::mono::MonoModule,
            Vec<kestrel_mir::mono::MonoVerifyError>,
        ),
        kestrel_codegen_cranelift::CodegenError,
    > {
        debug_assert!(stop.is_post_mono());
        let generic_functions = mir.functions.clone();

        let mut mono = kestrel_mir::mono::monomorphize(mir, &self.target).map_err(|errs| {
            let detail = errs
                .iter()
                .map(|e| e.to_string())
                .collect::<Vec<_>>()
                .join("; ");
            kestrel_codegen_cranelift::CodegenError::Unsupported(format!(
                "monomorphization failed with {} error(s): {detail}",
                errs.len(),
            ))
        })?;
        if stop == kestrel_mir::passes::Stage::Mono {
            return Ok((mono, Vec::new()));
        }

        kestrel_mir::passes::copy_propagation::eliminate_redundant_copies(&mut mono);
        kestrel_mir::passes::copy_propagation::eliminate_cross_block_copies(&mut mono);
        kestrel_mir::passes::copy_lifetime::run(&mut mono);
        self.record_mono_warnings(&mono);
        kestrel_mir::passes::copy_propagation::mark_independent_takes(&mut mono);
        if stop == kestrel_mir::passes::Stage::CopyProp {
            return Ok((mono, Vec::new()));
        }

        // Before expand — see the twin call site above for why the ordering is
        // load-bearing. Diagnostic only; no-op unless KESTREL_VERIFY_FLOW_MONO
        // is set.
        let _mono_flow = kestrel_mir::verify::verify_mono_flow(&mono);

        kestrel_mir::mono::expand::expand_destroy_copy(&mut mono, &generic_functions);
        // Diagnostic only; no-op unless KESTREL_DEBUG=audit-dup.
        kestrel_mir::mono::audit::run_audit(&mono);

        let mono_verify = kestrel_mir::mono::verify::verify_mono(&mono);
        Ok((mono, mono_verify.errors))
    }
}

/// Carry a shared-pipeline error (lowering, mono, verification — typed with
/// the Cranelift backend's error) into the LLVM backend's error, keeping its
/// variant. Wrapping its `Display` in `Unsupported` printed
/// "unsupported: unsupported: …" at -O1.
fn shared_pipeline_error_to_llvm(
    e: kestrel_codegen_cranelift::CodegenError,
) -> kestrel_codegen_llvm::CodegenError {
    use kestrel_codegen_cranelift::CodegenError as Shared;
    use kestrel_codegen_llvm::CodegenError as Llvm;
    match e {
        Shared::Unsupported(msg) => Llvm::Unsupported(msg),
        Shared::LinkerError(msg) => Llvm::LinkerError(msg),
        Shared::IoError(err) => Llvm::IoError(err),
        Shared::CompilationFailed(failures) => Llvm::CompilationFailed(failures),
        other => Llvm::Unsupported(other.to_string()),
    }
}
