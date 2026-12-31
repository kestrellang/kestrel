//! Kestrel CLI driver (lib).
//!
//! `kestrel build` compiles source files into an executable.
//! `kestrel check` reports errors and warnings without building.
//! `kestrel fmt` formats source files.
//! `kestrel dump <kind>` prints compiler-internal representations for triage.
//!
//! Dump kinds today: tokens, cst, mir, cranelift, llvm.
//!
//! For `mir`, `--stage <s>` (`-s`) selects which pipeline stage to print
//! (`--list-stages` lists them; `-s all` prints every stage). Default is `verify`.

mod fmt;

use clap::{Args, Parser, Subcommand, ValueEnum};
use kestrel_codegen::TargetConfig;
use kestrel_codegen_cranelift as cranelift_backend;
use kestrel_codegen_llvm as llvm_backend;
use kestrel_compiler::Compiler;

/// Code generation backend, chosen by optimization level (see `Backend::for_opt`).
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
enum Backend {
    /// Cranelift: fast compiles, used for unoptimized builds (`-O0`).
    Cranelift,
    /// LLVM 18 (via inkwell): used for optimized builds (`-O1`, `-O2`).
    Llvm,
}

/// Parses `--overflow-checks on|off`.
fn parse_on_off(s: &str) -> Result<bool, String> {
    match s {
        "on" => Ok(true),
        "off" => Ok(false),
        _ => Err(format!("expected `on` or `off`, got `{s}`")),
    }
}

impl Backend {
    /// `-O0` builds with Cranelift (compile speed); `-O1`/`-O2` with LLVM
    /// (code quality). The single place the backend is decided.
    fn for_opt(opt_level: u8) -> Backend {
        if opt_level == 0 {
            Backend::Cranelift
        } else {
            Backend::Llvm
        }
    }
}
use kestrel_compiler_driver::CompilerDriver;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

fn main() -> ExitCode {
    // Compile on a thread with a large stack: deeply nested input recurses
    // once per level (see `COMPILER_STACK_SIZE`).
    let worker = std::thread::Builder::new()
        .name("kestrel".into())
        .stack_size(kestrel_compiler::COMPILER_STACK_SIZE)
        .spawn(run)
        .expect("failed to spawn the compiler thread");
    match worker.join() {
        Ok(Ok(())) => ExitCode::SUCCESS,
        Ok(Err(code)) => code,
        Err(panic) => std::panic::resume_unwind(panic),
    }
}

fn run() -> Result<(), ExitCode> {
    let cli = Cli::parse();
    match cli.command {
        Command::Build(args) => build(&cli.globals, args),
        Command::Check(args) => check(&cli.globals, args),
        Command::Fmt(args) => fmt::fmt(&args, cli.globals.verbose),
        Command::Dump(args) => dump(&cli.globals, args),
    }
}

// ============================================================================
// CLI surface
// ============================================================================

#[derive(Parser)]
#[command(name = "kestrel", version, about = "The Kestrel compiler")]
struct Cli {
    #[command(subcommand)]
    command: Command,

    #[command(flatten)]
    globals: Globals,
}

#[derive(Args)]
struct Globals {
    /// Target triple for cross-compilation (e.g., x86_64-unknown-linux-gnu).
    #[arg(long, global = true)]
    target: Option<String>,

    /// Verbose output.
    #[arg(short, long, global = true)]
    verbose: bool,

    /// Path to the standard library (overrides `KESTREL_STD` and the default lookup).
    #[arg(long = "std", global = true, value_name = "PATH")]
    std_path: Option<String>,

    /// Disable the standard library.
    #[arg(long = "no-std", global = true)]
    no_std: bool,
}

#[derive(Subcommand)]
enum Command {
    /// Build an executable from source files.
    Build(BuildArgs),
    /// Report errors and warnings without building.
    ///
    /// Runs everything `build` does up to monomorphization, ownership and escape
    /// checks included. Doesn't need a `@main`, so it works on a library.
    Check(CheckArgs),
    /// Format source files in place.
    Fmt(fmt::FmtArgs),
    /// Dump a compiler-internal representation to stdout.
    ///
    /// Diagnostics always go to stderr, so `kestrel dump mir f.ks > out.txt`
    /// captures the dump while errors still show in the terminal.
    ///
    /// For working on the compiler: the output can change at any time.
    #[command(hide = true)]
    Dump(DumpArgs),
}

#[derive(Args)]
struct BuildArgs {
    /// Source files (.ks) to compile.
    #[arg(required = true)]
    files: Vec<String>,

    /// Output executable path (defaults to input basename).
    #[arg(short, long)]
    output: Option<String>,

    /// Optimization level: 0 = none (Cranelift backend), 1 = speed,
    /// 2 = speed + size (both LLVM backend).
    #[arg(
        short = 'O',
        long = "opt-level",
        value_name = "LEVEL",
        default_value = "0"
    )]
    opt_level: u8,

    /// Trap on integer overflow (`on`) or wrap (`off`). Defaults to on at
    /// `-O0` and off at `-O1`/`-O2`.
    #[arg(long = "overflow-checks", value_name = "on|off", value_parser = parse_on_off)]
    overflow_checks: Option<bool>,

    /// Link with a library (repeatable; use `:libname.a` for static).
    #[arg(short = 'l', long = "link", value_name = "LIBRARY")]
    libraries: Vec<String>,

    /// Add a library search path (repeatable).
    #[arg(short = 'L', long = "library-path", value_name = "PATH")]
    library_paths: Vec<String>,

    /// Link a macOS framework (repeatable).
    #[arg(long = "framework", value_name = "NAME")]
    frameworks: Vec<String>,

    /// Pass an argument straight to the linker driver (repeatable), e.g.
    /// `--link-arg=-sUSE_SDL=2` for Emscripten.
    #[arg(long = "link-arg", value_name = "ARG", allow_hyphen_values = true)]
    link_args: Vec<String>,
}

#[derive(Args)]
struct CheckArgs {
    /// Source files (.ks) to check.
    #[arg(required = true)]
    files: Vec<String>,

    /// Stop before MIR lowering, which skips the ownership and escape checks.
    /// For `scripts/frontend-oracle.py`, which compares front ends only.
    #[arg(long = "front-end-only", hide = true)]
    front_end_only: bool,
}

#[derive(Args)]
struct DumpArgs {
    /// Which representation to print.
    kind: DumpKind,

    /// Source files (.ks) to process.
    #[arg(required_unless_present = "list_stages")]
    files: Vec<String>,

    /// Filter output to functions whose name contains this substring.
    #[arg(long = "function", short = 'f')]
    function_filter: Option<String>,

    /// For `mir`: which pipeline stage to print (see `--list-stages`).
    /// Defaults to `verify`. `all` prints every stage.
    #[arg(long = "stage", short = 's', value_enum)]
    stage: Option<DumpStage>,

    /// List the MIR pipeline stages (for `--stage`) and exit.
    #[arg(long = "list-stages")]
    list_stages: bool,

    /// For `llvm`: optimization level of the printed IR (0-2).
    #[arg(short = 'O', default_value_t = 2, value_parser = clap::value_parser!(u8).range(0..=2))]
    opt_level: u8,
}

/// Stage selector for `kestrel dump mir -s <stage>`. Variants map 1:1 onto
/// [`kestrel_mir::passes::Stage`]; `All` is the meta-stage that prints them
/// all. clap derives the kebab spellings (`DropFix` → `drop-fix`), which match
/// `Stage::name()`.
#[derive(ValueEnum, Clone, Copy)]
enum DumpStage {
    Raw,
    DropFix,
    Thunk,
    DropShim,
    CloneShim,
    Layout,
    Verify,
    Mono,
    CopyProp,
    Expand,
    All,
}

impl DumpStage {
    /// The corresponding pipeline stage, or `None` for `All`.
    fn to_mir(self) -> Option<kestrel_mir::passes::Stage> {
        use kestrel_mir::passes::Stage;
        Some(match self {
            DumpStage::Raw => Stage::Raw,
            DumpStage::DropFix => Stage::DropFix,
            DumpStage::Thunk => Stage::Thunk,
            DumpStage::DropShim => Stage::DropShim,
            DumpStage::CloneShim => Stage::CloneShim,
            DumpStage::Layout => Stage::Layout,
            DumpStage::Verify => Stage::Verify,
            DumpStage::Mono => Stage::Mono,
            DumpStage::CopyProp => Stage::CopyProp,
            DumpStage::Expand => Stage::Expand,
            DumpStage::All => return None,
        })
    }
}

#[derive(ValueEnum, Clone, Copy)]
enum DumpKind {
    /// Token stream from the lexer.
    Tokens,
    /// Concrete syntax tree from the parser.
    Cst,
    /// MIR (OSSA) module.
    Mir,
    /// Cranelift IR via the MIR (OSSA) pipeline.
    Cranelift,
    /// Optimized LLVM IR for the whole module (honours `-O`, default `-O2`).
    Llvm,
}

// ============================================================================
// Build
// ============================================================================

fn build(globals: &Globals, args: BuildArgs) -> Result<(), ExitCode> {
    let (compiler, std_dir) = globals.load_compiler(&args.files)?;
    let driver = CompilerDriver::new(&compiler);
    driver.infer_all();
    // `build` produces an executable, so analysis enforces the `@main`
    // entry-point requirement (E618).
    driver.analyze_all(true);

    // Flush diagnostics before codegen — better to fail fast on type errors
    // than to surface a confusing MIR-lowering cascade downstream.
    // `emit_diagnostics`/`has_errors` cover both diagnostic halves (F17).
    // Analyzer warnings print here too (E461 unknown attribute, …); without
    // them a build silently accepted what `kestrel check` flags.
    driver.emit_diagnostics_with_warnings().ok();
    if driver.has_errors() {
        return Err(ExitCode::FAILURE);
    }

    let output_path = args
        .output
        .map(PathBuf::from)
        .unwrap_or_else(|| default_output_path(&args.files));

    if globals.verbose {
        eprintln!("  Building {}...", output_path.display());
    }

    let c_sources = collect_stdlib_c_sources(std_dir.as_deref());

    // `KESTREL_OPT` overrides `-O` (lets tools that shell out to `kestrel build`
    // — e.g. an older flock without `--release` — pick an optimization level).
    let opt_level = std::env::var("KESTREL_OPT")
        .ok()
        .and_then(|s| s.parse::<u8>().ok())
        .unwrap_or(args.opt_level);
    let backend = Backend::for_opt(opt_level);

    let result = match backend {
        Backend::Cranelift => {
            let options = cranelift_backend::CodegenOptions {
                opt_level,
                libraries: args.libraries,
                library_paths: args.library_paths,
                frameworks: args.frameworks,
                link_args: args.link_args,
                c_sources,
                overflow_checks_override: args.overflow_checks,
                ..Default::default()
            };
            compiler
                .compile_and_link(&output_path, &options)
                .map_err(|e| e.to_string())
        },
        Backend::Llvm => {
            let options = llvm_backend::CodegenOptions {
                opt_level,
                libraries: args.libraries,
                library_paths: args.library_paths,
                frameworks: args.frameworks,
                link_args: args.link_args,
                c_sources,
                overflow_checks_override: args.overflow_checks,
                ..Default::default()
            };
            compiler
                .compile_and_link_llvm(&output_path, &options)
                .map_err(|e| e.to_string())
        },
    };
    driver.emit_diagnostics().ok();
    emit_mono_warnings(&compiler);
    result.map_err(|e| {
        eprintln!("error: {}", e);
        ExitCode::FAILURE
    })?;

    if driver.has_errors() {
        return Err(ExitCode::FAILURE);
    }
    if globals.verbose {
        eprintln!("  Built successfully: {}", output_path.display());
    }

    // Skip the Compiler's teardown: dropping its memo tables takes ~4% of a
    // whole-program build, and the process exits immediately after. The
    // driver only borrows the compiler, so drop it first to release the
    // borrow. Leak is intentional — the OS reclaims everything on exit.
    drop(driver);
    std::mem::forget(compiler);
    Ok(())
}

// ============================================================================
// Check
// ============================================================================

/// `build` without codegen: the front end, then MIR lowering and verification,
/// where the ownership and escape checks live (E494, E503).
fn check(globals: &Globals, args: CheckArgs) -> Result<(), ExitCode> {
    let (compiler, _std_dir) = globals.load_compiler(&args.files)?;
    let driver = CompilerDriver::new(&compiler);
    driver.infer_all();
    // No binary, so no `@main` needed.
    driver.analyze_all(false);

    // As in `build`: don't lower a program the front end rejected.
    driver.emit_diagnostics_with_warnings().ok();
    if driver.has_errors() {
        return Err(ExitCode::FAILURE);
    }
    if args.front_end_only {
        return Ok(());
    }

    // Lowering accumulates coded diagnostics, then returns only a count.
    let lowered = compiler.lower_to_mir();
    driver.emit_diagnostics().ok();
    if let Err(e) = lowered {
        eprintln!("error: {e}");
        return Err(ExitCode::FAILURE);
    }
    if driver.has_errors() {
        return Err(ExitCode::FAILURE);
    }
    Ok(())
}

// ============================================================================
// Dump
// ============================================================================

fn dump(globals: &Globals, args: DumpArgs) -> Result<(), ExitCode> {
    // `--list-stages`: print the MIR pipeline stages and exit (no files needed).
    if args.list_stages {
        print_stage_list();
        return Ok(());
    }
    // `--stage` only makes sense for the MIR dump.
    if args.stage.is_some() && !matches!(args.kind, DumpKind::Mir) {
        eprintln!("error: --stage is only valid with `mir`");
        return Err(ExitCode::FAILURE);
    }

    // Tokens and CST are per-file lex/parse — no stdlib, no inference.
    if matches!(args.kind, DumpKind::Tokens | DumpKind::Cst) {
        return dump_syntax(args.kind, &args.files, globals.verbose);
    }

    let (compiler, _std_dir) = globals.load_compiler(&args.files)?;
    let driver = CompilerDriver::new(&compiler);
    driver.infer_all();
    // `dump` is not producing a binary — don't require a `@main`.
    driver.analyze_all(false);

    // Each arm reports an abort as a message rather than returning: MIR
    // lowering and codegen *accumulate* rich coded diagnostics (E494-E496) and
    // then return only a count, so returning early here would construct their
    // spans, codes and notes and throw them away (F18).
    let outcome: Result<(), String> = match args.kind {
        DumpKind::Mir => dump_mir(&compiler, args.stage, args.function_filter.as_deref()),
        DumpKind::Cranelift => dump_cranelift(&compiler),
        DumpKind::Llvm => dump_llvm(&compiler, args.opt_level),
        DumpKind::Tokens | DumpKind::Cst => unreachable!("handled above"),
    };

    // Both halves, always — before the summary line, so the coded diagnostic
    // is what the user reads and the count is just the epilogue.
    driver.emit_diagnostics().ok();
    if let Err(message) = outcome {
        eprintln!("error: {message}");
        return Err(ExitCode::FAILURE);
    }
    if driver.has_errors() {
        Err(ExitCode::FAILURE)
    } else {
        Ok(())
    }
}

/// Print cranelift IR for the whole module. Errors are returned, not printed,
/// so `dump` can flush accumulated diagnostics first (F18).
fn dump_cranelift(compiler: &Compiler) -> Result<(), String> {
    let target = compiler.target();
    let mir = compiler.lower_to_mir().map_err(|e| e.to_string())?;
    let mono = compiler.monomorphize_mir(mir).map_err(|e| e.to_string())?;
    let options = cranelift_backend::CodegenOptions {
        emit_clif: true,
        ..Default::default()
    };
    let result = cranelift_backend::compile(&mono, target, &options).map_err(|e| e.to_string())?;
    for (name, clif) in &result.clif_text {
        println!("; function: {name}");
        print!("{clif}");
        println!();
    }
    Ok(())
}

/// Print the optimized LLVM IR for the whole module at `opt_level`.
fn dump_llvm(compiler: &Compiler, opt_level: u8) -> Result<(), String> {
    let target = compiler.target();
    let mir = compiler.lower_to_mir().map_err(|e| e.to_string())?;
    let mono = compiler.monomorphize_mir(mir).map_err(|e| e.to_string())?;
    let options = llvm_backend::CodegenOptions {
        opt_level,
        emit_ir: true,
        ..Default::default()
    };
    let result = llvm_backend::compile(&mono, target, &options).map_err(|e| e.to_string())?;
    print!("{}", result.module_ir.unwrap_or_default());
    Ok(())
}

/// Print the MIR module at the requested `stage` (default `verify`).
///
/// `verify` (and the default) preserves the historical abort-on-verify-error
/// behavior. Every other stage is best-effort: it prints whatever the stage
/// produced and surfaces any verify errors as stderr warnings. The only hard
/// failure off the default path is a monomorphization error (no module to show).
fn dump_mir(
    compiler: &Compiler,
    stage: Option<DumpStage>,
    filter: Option<&str>,
) -> Result<(), String> {
    use kestrel_mir::passes::Stage;

    match stage.unwrap_or(DumpStage::Verify).to_mir() {
        // Default / explicit `verify`: keep aborting on verify error.
        Some(Stage::Verify) => {
            let mir = compiler.lower_to_mir().map_err(|e| e.to_string())?;
            print_mir(&mir, filter);
        },
        // Pre-mono intermediate stages (raw..layout): best-effort, no verify.
        Some(s) if s.is_pre_mono() => {
            let (mir, errors) = compiler.lower_to_mir_stage(s);
            // Best-effort stage: show the module, but don't swallow what verify
            // found (the post-mono arm below does the same) — F18.
            for e in &errors {
                eprintln!("warning: verify: {}", e.message);
            }
            print_mir(&mir, filter);
        },
        // Post-mono stages (mono / copy-prop / expand): best-effort; only a hard
        // monomorphization failure aborts (there'd be no module to print).
        Some(s) => {
            let mir = compiler.lower_to_mir().map_err(|e| e.to_string())?;
            let (mono, mono_errors) = compiler
                .monomorphize_mir_until(mir, s)
                .map_err(|e| e.to_string())?;
            for e in &mono_errors {
                eprintln!("warning: mono-verify: {}", e.message);
            }
            print_mono(&mono, filter);
        },
        // `--stage all`: every stage, best-effort, never aborts.
        None => dump_all_mir_stages(compiler, filter),
    }
    Ok(())
}

/// Print every pipeline stage, each under a `=== <stage> ===` header. Fully
/// best-effort — re-runs lowering per stage and never aborts.
fn dump_all_mir_stages(compiler: &Compiler, filter: Option<&str>) {
    use kestrel_mir::passes::Stage;

    for s in Stage::ORDER.into_iter().filter(|s| s.is_pre_mono()) {
        println!("=== {} ===", s.name());
        let (mir, _errors) = compiler.lower_to_mir_stage(s);
        print_mir(&mir, filter);
        println!();
    }
    for s in Stage::ORDER.into_iter().filter(|s| s.is_post_mono()) {
        println!("=== {} ===", s.name());
        // Post-mono needs a fully-lowered pre-mono module; re-lower best-effort.
        let (mir, _) = compiler.lower_to_mir_stage(Stage::Verify);
        match compiler.monomorphize_mir_until(mir, s) {
            Ok((mono, mono_errors)) => {
                for e in &mono_errors {
                    eprintln!("warning: mono-verify: {}", e.message);
                }
                print_mono(&mono, filter);
            },
            Err(e) => println!("; <unavailable: {e}>"),
        }
        println!();
    }
}

fn print_mir(mir: &kestrel_mir::MirModule, filter: Option<&str>) {
    match filter {
        Some(f) => print!("{}", kestrel_mir::display::display_module_filtered(mir, f)),
        None => print!("{}", kestrel_mir::display::display_module(mir)),
    }
}

fn print_mono(mono: &kestrel_mir::mono::MonoModule, filter: Option<&str>) {
    match filter {
        Some(f) => print!(
            "{}",
            kestrel_mir::display::display_mono_module_filtered(mono, f)
        ),
        None => print!("{}", kestrel_mir::display::display_mono_module(mono)),
    }
}

/// Print the ordered MIR pipeline stages for `--list-stages`.
fn print_stage_list() {
    use kestrel_mir::passes::Stage;
    println!("MIR (OSSA) pipeline stages, in order:");
    for s in Stage::ORDER {
        if s == Stage::Verify {
            println!("  {} (default)", s.name());
        } else {
            println!("  {}", s.name());
        }
    }
    println!("  all (every stage, with `=== <stage> ===` headers)");
}

fn dump_syntax(kind: DumpKind, files: &[String], verbose: bool) -> Result<(), ExitCode> {
    let mut compiler = Compiler::new();
    for file in files {
        if verbose {
            eprintln!("  Reading {}", file);
        }
        let source = std::fs::read_to_string(file).map_err(|e| {
            eprintln!("error: failed to read {}: {}", file, e);
            ExitCode::FAILURE
        })?;
        let entity = compiler.set_source(file, source);

        match kind {
            DumpKind::Tokens => {
                println!("; tokens: {}", file);
                for tok in compiler.lex(entity) {
                    println!("  {:?} @ {}..{}", tok.value, tok.span.start, tok.span.end);
                }
                println!();
            },
            DumpKind::Cst => {
                println!("; cst: {}", file);
                // SyntaxNode's Debug format is the tree-view CST representation.
                println!("{:#?}", compiler.parse(entity).tree());
            },
            _ => unreachable!("dump_syntax called with non-syntax kind"),
        }
    }

    let driver = CompilerDriver::new(&compiler);
    driver.emit_diagnostics().ok();
    if driver.has_errors() {
        Err(ExitCode::FAILURE)
    } else {
        Ok(())
    }
}

// ============================================================================
// Globals helpers
// ============================================================================

impl Globals {
    /// Build a Compiler, loading stdlib (unless `--no-std`) and every input file.
    /// Returns the compiler and the stdlib directory (if loaded).
    fn load_compiler(&self, files: &[String]) -> Result<(Compiler, Option<PathBuf>), ExitCode> {
        let mut compiler = Compiler::new().with_target(self.target()?);
        let mut std_dir_out = None;

        if !self.no_std {
            let std_dir = match self.std_path.as_deref() {
                Some(p) => PathBuf::from(p),
                None => kestrel_compiler::stdlib_path::default_std_path().map_err(|e| {
                    eprintln!("error: could not locate the Kestrel stdlib");
                    for (source, path) in &e.tried {
                        eprintln!("  tried {} -> {}", source, path.display());
                    }
                    eprintln!("hint: set KESTREL_STD or pass --std <path>");
                    ExitCode::FAILURE
                })?,
            };
            if self.verbose {
                eprintln!("  Loading stdlib from {}", std_dir.display());
            }
            compiler.load_std_dir(&std_dir);
            std_dir_out = Some(std_dir);
        }

        for file in files {
            if self.verbose {
                eprintln!("  Reading {}", file);
            }
            let source = std::fs::read_to_string(file).map_err(|e| {
                eprintln!("error: failed to read {}: {}", file, e);
                ExitCode::FAILURE
            })?;
            let entity = compiler.set_source(file, source);
            compiler.build(entity);
        }
        Ok((compiler, std_dir_out))
    }

    /// The compilation target from `--target`, falling back to the host. Every
    /// stage (`@platform`, MIR layout, codegen) reads this one value.
    fn target(&self) -> Result<TargetConfig, ExitCode> {
        match self.target.as_deref() {
            Some(triple) => TargetConfig::from_triple(triple).map_err(|e| {
                eprintln!("error: {}", e);
                ExitCode::FAILURE
            }),
            None => Ok(TargetConfig::host()),
        }
    }
}

// ============================================================================
// Small helpers
// ============================================================================

/// Collect .c files from the stdlib directory that need to be compiled and linked.
fn collect_stdlib_c_sources(std_dir: Option<&Path>) -> Vec<PathBuf> {
    kestrel_compiler::stdlib_path::stdlib_c_sources(std_dir)
}

fn default_output_path(files: &[String]) -> PathBuf {
    let stem = Path::new(&files[0])
        .file_stem()
        .unwrap_or_default()
        .to_string_lossy();
    if cfg!(windows) {
        PathBuf::from(format!("{}.exe", stem))
    } else {
        PathBuf::from(stem.as_ref())
    }
}
/// Emit warnings found after monomorphization (E507) to stderr. They are not
/// in the query-accumulated stream `emit_diagnostics` prints.
fn emit_mono_warnings(compiler: &Compiler) {
    let warnings = compiler.mono_warnings();
    if warnings.is_empty() {
        return;
    }
    let files =
        kestrel_compiler::diagnostic::WorldFiles::from_world(compiler.world(), compiler.files());
    kestrel_reporting::emit_all(&files, &warnings).ok();
}
