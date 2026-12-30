//! Persistent `Compiler` owned by a dedicated thread.
//!
//! Why a thread (and not `Arc<Mutex<Compiler>>`): `kestrel_hecs::World`
//! holds `RefCell`s for query and accumulator storage, so it is `!Send`.
//! It cannot live behind `tokio::sync::Mutex` (which requires `Send`)
//! and cannot cross `spawn_blocking` boundaries. A single dedicated
//! thread that owns the `Compiler` end-to-end is the simplest fix and
//! also serializes access — which we'd need anyway since hECS is
//! single-threaded internally.
//!
//! ## Invalidation
//!
//! Before each job the worker brings its `Compiler` to the job's source
//! snapshot: files that changed, appeared or went away are despawned and
//! rebuilt, in the std as in user code. Every other file keeps its entities
//! and cached query results, so downstream queries (infer, analyze) hit the
//! cache for bodies that didn't change.
//!
//! ## Scheduling
//!
//! Two kinds of work share the thread:
//!
//! - **Requests** ([`CompilerHandle::with_compiler`]) answer something the
//!   user is waiting for. They run in order, ahead of any check. One whose
//!   caller has gone away (the client cancelled it) is skipped.
//! - **The check** ([`CompilerHandle::check`]) recomputes diagnostics. There is
//!   at most one: a newer check replaces an older one, running or not. It
//!   polls [`Preempt`] between bodies and steps aside for requests, then
//!   starts over; what it had finished is in the query cache, so starting
//!   over costs little and always gets further than the last time.

use std::collections::VecDeque;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};

use kestrel_compiler::Compiler;
use kestrel_hecs::Entity;
use tokio::sync::oneshot;

use crate::sources::{Origin, Sources};

/// A one-shot unit of work. Closes over its own `oneshot::Sender`.
struct Request {
    sources: Sources,
    job: Box<dyn FnOnce(&Compiler) + Send>,
    /// Whether nobody is waiting for the answer any more.
    abandoned: Box<dyn Fn() -> bool + Send>,
}

/// The diagnostics pass. `run` returns `false` when it stopped early.
struct Check {
    sources: Sources,
    run: Box<dyn FnMut(&Compiler, &Preempt) -> bool + Send>,
    abandoned: Box<dyn Fn() -> bool + Send>,
}

enum Work {
    Request(Request),
    Check(Check),
}

#[derive(Default)]
struct Queue {
    requests: VecDeque<Request>,
    check: Option<Check>,
    closed: bool,
}

#[derive(Default)]
struct Shared {
    queue: Mutex<Queue>,
    ready: Condvar,
}

impl Shared {
    /// Jobs run outside the lock, so a poisoned queue is still consistent.
    fn lock(&self) -> MutexGuard<'_, Queue> {
        self.queue.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn submit(&self, add: impl FnOnce(&mut Queue)) {
        add(&mut self.lock());
        self.ready.notify_one();
    }

    /// The next thing to do, blocking until there is one. `None` once every
    /// handle is gone.
    fn next(&self) -> Option<Work> {
        let mut queue = self.lock();
        loop {
            if queue.closed {
                return None;
            }
            if let Some(request) = queue.requests.pop_front() {
                return Some(Work::Request(request));
            }
            if let Some(check) = queue.check.take() {
                return Some(Work::Check(check));
            }
            queue = self
                .ready
                .wait(queue)
                .unwrap_or_else(PoisonError::into_inner);
        }
    }

    /// Put back a check that stepped aside, unless a newer one is queued.
    fn resume_later(&self, check: Check) {
        self.lock().check.get_or_insert(check);
    }
}

/// Tells a running check whether to step aside.
pub struct Preempt<'a> {
    shared: Option<&'a Shared>,
}

impl Preempt<'_> {
    /// For running a check outside the worker, to completion.
    pub const NEVER: Preempt<'static> = Preempt { shared: None };

    pub fn requested(&self) -> bool {
        self.shared.is_some_and(|shared| {
            let queue = shared.lock();
            queue.closed || !queue.requests.is_empty() || queue.check.is_some()
        })
    }
}

/// Closes the queue when the last handle is dropped, which ends the worker.
struct Closer(Arc<Shared>);

impl Drop for Closer {
    fn drop(&mut self) {
        self.0.submit(|queue| queue.closed = true);
    }
}

/// A clonable, `Send + Sync` handle to the worker thread.
#[derive(Clone)]
pub struct CompilerHandle {
    worker: Arc<Closer>,
}

impl CompilerHandle {
    /// Spawn the worker thread and return its handle.
    ///
    /// `on_panic` hears about a job that panicked; the worker carries on.
    pub fn spawn_reporting(on_panic: impl Fn(String) + Send + 'static) -> Self {
        let shared = Arc::new(Shared::default());
        let queue = shared.clone();
        std::thread::Builder::new()
            .name("kestrel-compiler-worker".into())
            .stack_size(kestrel_compiler::COMPILER_STACK_SIZE)
            .spawn(move || run_worker(&queue, on_panic))
            .expect("failed to spawn compiler worker");
        Self {
            worker: Arc::new(Closer(shared)),
        }
    }

    pub fn spawn() -> Self {
        Self::spawn_reporting(|_| {})
    }

    /// Run `f` against the persistent `Compiler`, synced to `sources`.
    /// `None` if the worker has shut down or `f` panicked.
    pub async fn with_compiler<R, F>(&self, sources: Sources, f: F) -> Option<R>
    where
        R: Send + 'static,
        F: FnOnce(&Compiler) -> R + Send + 'static,
    {
        let (reply, answer) = oneshot::channel::<R>();
        // Shared by the job (which consumes it) and the abandoned test.
        let reply = Arc::new(Mutex::new(Some(reply)));
        let waiting = reply.clone();
        self.worker.0.submit(|queue| {
            queue.requests.push_back(Request {
                sources,
                job: Box::new(move |compiler| send_reply(&reply, f(compiler))),
                abandoned: Box::new(move || is_abandoned(&waiting)),
            });
        });
        answer.await.ok()
    }

    /// Run the diagnostics pass `f` when no request is waiting. `f` returns
    /// `None` when [`Preempt::requested`] made it stop, and is called again
    /// later. `None` if a newer check replaced this one, or `f` panicked.
    pub async fn check<R, F>(&self, sources: Sources, mut f: F) -> Option<R>
    where
        R: Send + 'static,
        F: FnMut(&Compiler, &Preempt) -> Option<R> + Send + 'static,
    {
        let (reply, answer) = oneshot::channel::<R>();
        let reply = Arc::new(Mutex::new(Some(reply)));
        let waiting = reply.clone();
        self.worker.0.submit(|queue| {
            queue.check = Some(Check {
                sources,
                run: Box::new(move |compiler, preempt| {
                    let result = f(compiler, preempt);
                    let finished = result.is_some();
                    if let Some(result) = result {
                        send_reply(&reply, result);
                    }
                    finished
                }),
                abandoned: Box::new(move || is_abandoned(&waiting)),
            });
        });
        answer.await.ok()
    }
}

type Reply<R> = Arc<Mutex<Option<oneshot::Sender<R>>>>;

fn send_reply<R>(reply: &Reply<R>, result: R) {
    let sender = reply.lock().unwrap_or_else(PoisonError::into_inner).take();
    if let Some(sender) = sender {
        let _ = sender.send(result);
    }
}

fn is_abandoned<R>(reply: &Reply<R>) -> bool {
    reply
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .as_ref()
        .is_none_or(oneshot::Sender::is_closed)
}

/// Worker-thread state. Lives for the lifetime of the worker.
struct WorkerState {
    compiler: Compiler,
    /// The snapshot `compiler` holds.
    sources: Sources,
}

impl WorkerState {
    fn fresh() -> Self {
        Self {
            compiler: Compiler::new(),
            sources: Sources::default(),
        }
    }

    /// Bring the compiler to `sources`, rebuilding only what differs.
    fn sync(&mut self, sources: &Sources) {
        if self.sources.is_same_snapshot(sources) {
            return;
        }

        let stale: Vec<Entity> = self
            .sources
            .iter()
            .filter(|(path, old)| sources.file(path).is_none_or(|new| !new.same_as(old)))
            .filter_map(|(path, _)| self.compiler.files().get(path).copied())
            .collect();
        let mut to_build: Vec<_> = sources
            .iter()
            .filter(|(path, new)| self.sources.file(path).is_none_or(|old| !old.same_as(new)))
            .collect();
        self.sources = sources.clone();
        if stale.is_empty() && to_build.is_empty() {
            return;
        }

        for file in stale {
            self.compiler.unbuild_file(file);
        }
        // One revision for the batch, so change tracking sees it as a unit.
        self.compiler.begin_revision();
        // The std first, then by path: the order must not depend on the map.
        to_build.sort_by_key(|(path, file)| (file.origin, *path));
        for (path, file) in to_build {
            let text = file.index.text().to_string();
            let entity = match file.origin {
                Origin::Std => self.compiler.set_std_source(path, text),
                Origin::Package | Origin::User => self.compiler.set_source(path, text),
            };
            self.compiler.build(entity);
        }
    }
}

fn run_worker(shared: &Shared, on_panic: impl Fn(String)) {
    let mut state = WorkerState::fresh();
    let verify = kestrel_debug::is_enabled("lsp-verify");
    while let Some(work) = shared.next() {
        // A job can panic on unexpected compiler state. Report it rather than
        // killing the worker: the caller's reply channel closes and it gets
        // `None`, which every caller handles.
        let outcome = catch_unwind(AssertUnwindSafe(|| run_work(&mut state, shared, work)));
        if let Err(payload) = outcome {
            on_panic(panic_message(&*payload));
        }
        if verify {
            verify_against_fresh(&state);
        }
    }
}

fn run_work(state: &mut WorkerState, shared: &Shared, work: Work) {
    match work {
        Work::Request(request) => {
            if (request.abandoned)() {
                return;
            }
            state.sync(&request.sources);
            (request.job)(&state.compiler);
        },
        Work::Check(mut check) => {
            // An edit asks for a check of its own, so one for older text is
            // not worth going back for.
            let outdated = check.sources.revision() < state.sources.revision();
            if outdated || (check.abandoned)() {
                return;
            }
            state.sync(&check.sources);
            let preempt = Preempt {
                shared: Some(shared),
            };
            if !(check.run)(&state.compiler, &preempt) {
                shared.resume_later(check);
            }
        },
    }
}

fn panic_message(payload: &(dyn std::any::Any + Send)) -> String {
    payload
        .downcast_ref::<&str>()
        .map(ToString::to_string)
        .or_else(|| payload.downcast_ref::<String>().cloned())
        .unwrap_or_else(|| "unknown panic".to_string())
}

/// Every diagnostic message of `compiler`'s whole program, sorted.
fn all_messages(compiler: &Compiler) -> Vec<String> {
    let driver = kestrel_compiler_driver::CompilerDriver::new(compiler);
    let _ = driver.infer_all();
    let analyzed = driver.analyze_all(false).diagnostics;
    let mut messages: Vec<String> = compiler
        .diagnostics()
        .into_iter()
        .map(|d| d.message)
        .chain(analyzed.into_iter().map(|d| d.message))
        .collect();
    messages.sort();
    messages
}

/// Debug-only sanity check: build a fresh `Compiler` from the same source
/// set, run the standard analysis pipeline on both, and trace when their
/// diagnostics diverge. Off by default; gated by `KESTREL_DEBUG=lsp-verify`.
///
/// If the sets differ, the persistent path almost certainly has a bug:
/// entities not cleaned up, or a stale memo.
fn verify_against_fresh(state: &WorkerState) {
    let mut fresh = WorkerState::fresh();
    fresh.sync(&state.sources);
    let fresh = all_messages(&fresh.compiler);
    let live = all_messages(&state.compiler);
    if live == fresh {
        return;
    }
    let only_in = |a: &[String], b: &[String]| -> Vec<String> {
        a.iter()
            .filter(|m| !b.contains(m))
            .take(5)
            .cloned()
            .collect()
    };
    kestrel_debug::ktrace!(
        "lsp-verify",
        "diagnostics differ: persistent={}, fresh={}",
        live.len(),
        fresh.len()
    );
    kestrel_debug::ktrace!(
        "lsp-verify",
        "  only persistent: {:?}",
        only_in(&live, &fresh)
    );
    kestrel_debug::ktrace!("lsp-verify", "  only fresh: {:?}", only_in(&fresh, &live));
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sources::SourceFile;
    use kestrel_ast_builder::FileId;
    use std::collections::HashMap;

    type Files = HashMap<String, String>;

    fn snapshot(stdlib: &Files, user: &Files) -> Sources {
        let mut sources = Sources::default();
        for (files, origin) in [(stdlib, Origin::Std), (user, Origin::User)] {
            for (path, text) in files {
                sources.insert(path.clone(), SourceFile::new(origin, text.as_str()));
            }
        }
        sources
    }

    fn sync(state: &mut WorkerState, stdlib: &Files, user: &Files) {
        state.sync(&snapshot(stdlib, user));
    }

    /// `f` on the worker, with the entity of each path.
    async fn on_worker<R: Send + 'static>(
        handle: &CompilerHandle,
        stdlib: &Files,
        user: &Files,
        f: impl FnOnce(&Compiler, &HashMap<String, Entity>) -> R + Send + 'static,
    ) -> Option<R> {
        handle
            .with_compiler(snapshot(stdlib, user), |c| f(c, c.files()))
            .await
    }

    fn arc_map(pairs: &[(&str, &str)]) -> Arc<HashMap<String, String>> {
        Arc::new(
            pairs
                .iter()
                .map(|(k, v)| ((*k).to_string(), (*v).to_string()))
                .collect(),
        )
    }

    /// A check that is running steps aside for a request and finishes after.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_request_overtakes_a_running_check() {
        let handle = CompilerHandle::spawn();
        let (started, wait_started) = oneshot::channel();
        let mut started = Some(started);
        let mut runs = 0;
        let checker = handle.clone();
        let check = tokio::spawn(async move {
            checker
                .check(Sources::default(), move |_, preempt| {
                    runs += 1;
                    if let Some(started) = started.take() {
                        started.send(()).unwrap();
                        while !preempt.requested() {
                            std::thread::yield_now();
                        }
                        return None;
                    }
                    Some(runs)
                })
                .await
        });
        wait_started.await.unwrap();
        let answer = handle.with_compiler(Sources::default(), |_| "hover").await;
        assert_eq!(answer, Some("hover"));
        assert_eq!(check.await.unwrap(), Some(2));
    }

    /// Only the newest check is worth finishing.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_newer_check_replaces_a_running_one() {
        let handle = CompilerHandle::spawn();
        let (started, wait_started) = oneshot::channel();
        let mut started = Some(started);
        let checker = handle.clone();
        let old = tokio::spawn(async move {
            checker
                .check(Sources::default(), move |_, preempt| -> Option<&str> {
                    if let Some(started) = started.take() {
                        started.send(()).unwrap();
                    }
                    while !preempt.requested() {
                        std::thread::yield_now();
                    }
                    None
                })
                .await
        });
        wait_started.await.unwrap();
        let new = handle.check(Sources::default(), |_, _| Some("new")).await;
        assert_eq!(new, Some("new"));
        assert_eq!(old.await.unwrap(), None);
    }

    /// A request whose caller has gone away is not worth running.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_cancelled_request_is_skipped() {
        let handle = CompilerHandle::spawn();
        let (release, wait_release) = std::sync::mpsc::channel::<()>();
        let (started, wait_started) = oneshot::channel::<()>();
        let blocker = handle.clone();
        let blocker = tokio::spawn(async move {
            blocker
                .with_compiler(Sources::default(), move |_| {
                    started.send(()).unwrap();
                    wait_release.recv().unwrap()
                })
                .await
        });
        // The worker must be busy before the request it should skip arrives.
        wait_started.await.unwrap();
        let ran = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let seen = ran.clone();
        let cancelled = handle.with_compiler(Sources::default(), move |_| {
            seen.store(true, std::sync::atomic::Ordering::SeqCst);
        });
        // Queues the request, then drops it unanswered.
        let _ = tokio::time::timeout(std::time::Duration::from_millis(10), cancelled).await;
        release.send(()).unwrap();
        blocker.await.unwrap();
        handle.with_compiler(Sources::default(), |_| ()).await;
        assert!(!ran.load(std::sync::atomic::Ordering::SeqCst));
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_panic_is_reported_and_survived() {
        let (report, reported) = std::sync::mpsc::channel();
        let handle = CompilerHandle::spawn_reporting(move |m| report.send(m).unwrap());
        let sources = Sources::default();
        let none = handle
            .with_compiler(sources.clone(), |_| -> () { panic!("boom") })
            .await;
        assert_eq!(none, None);
        assert_eq!(reported.recv().unwrap(), "boom");
        assert_eq!(handle.with_compiler(sources, |_| 1).await, Some(1));
    }

    /// Editing one std file must not rebuild the others.
    #[test]
    fn a_std_edit_rebuilds_one_file() {
        let mut state = WorkerState::fresh();
        let user = Files::new();
        let std = |b: &str| -> Files {
            [("/std/a.ks", "module std.a\n"), ("/std/b.ks", b)]
                .into_iter()
                .map(|(p, t)| (p.to_string(), t.to_string()))
                .collect()
        };
        sync(&mut state, &std("module std.b\n"), &user);
        let before = state.compiler.files().clone();
        sync(&mut state, &std("module std.b\nstruct B {}\n"), &user);
        let after = state.compiler.files();
        assert_eq!(before["/std/a.ks"], after["/std/a.ks"]);
        assert_ne!(before["/std/b.ks"], after["/std/b.ks"]);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn first_request_loads_stdlib_and_user() {
        let handle = CompilerHandle::spawn();
        let stdlib = arc_map(&[]);
        let user = arc_map(&[("/u/main.ks", "module Main\nstruct A {}")]);

        let count = on_worker(&handle, &stdlib, &user, |compiler, by_path| {
            assert!(by_path.contains_key("/u/main.ks"));
            compiler.world().iter_component::<FileId>().count()
        })
        .await
        .unwrap();
        assert!(count > 0);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn second_request_unchanged_user_skips_rebuild() {
        // If user_sources is byte-equal to last call, the worker must
        // not despawn/rebuild — verify the file entity is the same.
        let handle = CompilerHandle::spawn();
        let stdlib = arc_map(&[]);
        let user = arc_map(&[("/u/main.ks", "module Main")]);

        let e1: Entity = on_worker(&handle, &stdlib, &user, |_, by_path| by_path["/u/main.ks"])
            .await
            .unwrap();
        let e2: Entity = on_worker(&handle, &stdlib, &user, |_, by_path| by_path["/u/main.ks"])
            .await
            .unwrap();
        assert_eq!(e1, e2, "unchanged user must not rebuild file entity");
    }

    #[tokio::test(flavor = "current_thread")]
    async fn changing_user_text_rebuilds_user_files() {
        let handle = CompilerHandle::spawn();
        let stdlib = arc_map(&[]);
        let user_v1 = arc_map(&[("/u/m.ks", "module M")]);
        let user_v2 = arc_map(&[("/u/m.ks", "module M\nstruct B {}")]);

        let e1: Entity = on_worker(&handle, &stdlib, &user_v1, |_, b| b["/u/m.ks"])
            .await
            .unwrap();
        let e2: Entity = on_worker(&handle, &stdlib, &user_v2, |_, b| b["/u/m.ks"])
            .await
            .unwrap();
        assert_ne!(e1, e2, "changed user source must allocate a new entity");
    }

    #[tokio::test(flavor = "current_thread")]
    async fn incremental_preserves_unchanged_file_entities() {
        // When one file changes, other files' entities must survive.
        let handle = CompilerHandle::spawn();
        let stdlib = arc_map(&[]);
        let user_v1 = arc_map(&[("/u/a.ks", "module A"), ("/u/b.ks", "module B")]);
        let user_v2 = arc_map(&[
            ("/u/a.ks", "module A"),
            ("/u/b.ks", "module B\nstruct X {}"),
        ]);

        let (ea1, eb1): (Entity, Entity) = on_worker(&handle, &stdlib, &user_v1, |_, b| {
            (b["/u/a.ks"], b["/u/b.ks"])
        })
        .await
        .unwrap();
        let (ea2, eb2): (Entity, Entity) = on_worker(&handle, &stdlib, &user_v2, |_, b| {
            (b["/u/a.ks"], b["/u/b.ks"])
        })
        .await
        .unwrap();
        assert_eq!(ea1, ea2, "unchanged file A must keep its entity");
        assert_ne!(eb1, eb2, "changed file B must get a new entity");
    }

    #[tokio::test(flavor = "current_thread")]
    async fn incremental_handles_added_and_removed_files() {
        let handle = CompilerHandle::spawn();
        let stdlib = arc_map(&[]);
        let user_v1 = arc_map(&[("/u/a.ks", "module A"), ("/u/b.ks", "module B")]);
        // Remove b.ks, add c.ks
        let user_v2 = arc_map(&[("/u/a.ks", "module A"), ("/u/c.ks", "module C")]);

        let ea1: Entity = on_worker(&handle, &stdlib, &user_v1, |_, b| b["/u/a.ks"])
            .await
            .unwrap();
        let result: (Entity, bool) = on_worker(&handle, &stdlib, &user_v2, |_, b| {
            (b["/u/a.ks"], b.contains_key("/u/b.ks"))
        })
        .await
        .unwrap();
        assert_eq!(ea1, result.0, "unchanged file A must keep its entity");
        assert!(!result.1, "removed file B must be gone from by_path");
    }

    #[tokio::test(flavor = "current_thread")]
    async fn unchanged_user_keeps_query_cache_warm() {
        // Two consecutive identical-input requests should run the parse
        // query once, not twice. Uses Compiler::query_exec_count to
        // distinguish a cache hit from a re-execution.
        let handle = CompilerHandle::spawn();
        let stdlib = arc_map(&[]);
        let user = arc_map(&[("/u/m.ks", "module M\nstruct A {}\nstruct B {}")]);

        let after1: u64 = on_worker(&handle, &stdlib, &user, |c, b| {
            let _ = c.parse(b["/u/m.ks"]);
            c.query_exec_count()
        })
        .await
        .unwrap();
        let after2: u64 = on_worker(&handle, &stdlib, &user, |c, b| {
            let _ = c.parse(b["/u/m.ks"]);
            c.query_exec_count()
        })
        .await
        .unwrap();
        assert_eq!(
            after1, after2,
            "second identical call must hit the parse cache"
        );
    }

    /// Mirrors the LSP first-build sequence: load stdlib, then call
    /// `begin_revision()` (the boundary we add in `rebuild_files`),
    /// then build a user file. Compare diagnostics against a "no
    /// boundary" build (CLI-style). Any divergence proves the
    /// revision boundary itself is the culprit.
    #[test]
    fn revision_boundary_does_not_change_diagnostics() {
        use kestrel_compiler::Compiler;
        use kestrel_compiler_driver::CompilerDriver;

        let std_dir = kestrel_compiler::stdlib_path::repo_std_path();
        let std_dir = std_dir.as_path();

        let user_src = "module hello\n\
                        public func add(x: Int64, y: Int64) -> Int64 { x + y }\n\
                        public struct Point { public var x: Int64; public var y: Int64 }\n\
                        public func origin() -> Point { Point(x: 0, y: 0) }\n";
        let user_path = "/tmp/repro_main.ks";

        // CLI-style: single revision.
        let cli_diags = {
            let mut c = Compiler::new();
            c.load_std_dir(std_dir);
            let e = c.set_source(user_path, user_src.into());
            c.build(e);
            let d = CompilerDriver::new(&c);
            let _ = d.infer_all();
            let _ = d.analyze_all(false);
            c.diagnostics()
                .iter()
                .map(|d| d.message.clone())
                .collect::<Vec<_>>()
        };

        // LSP-style: extra begin_revision() between stdlib and user.
        let lsp_diags = {
            let mut c = Compiler::new();
            c.load_std_dir(std_dir);
            c.begin_revision();
            let e = c.set_source(user_path, user_src.into());
            c.build(e);
            let d = CompilerDriver::new(&c);
            let _ = d.infer_all();
            let _ = d.analyze_all(false);
            c.diagnostics()
                .iter()
                .map(|d| d.message.clone())
                .collect::<Vec<_>>()
        };

        assert_eq!(
            cli_diags, lsp_diags,
            "extra begin_revision() between stdlib and user code changed diagnostics; cli={cli_diags:?} lsp={lsp_diags:?}"
        );
    }

    /// Reproduce the actual LSP first-build flow against the same files
    /// VS Code is opening: stdlib loaded via `WorkerState::sync`,
    /// then user file (lang/hello/main.ks) the same way.
    /// Compare diagnostics with a CLI-style single-Compiler build.
    #[test]
    fn worker_first_build_matches_cli_for_hello() {
        use kestrel_compiler::Compiler;
        use kestrel_compiler_driver::CompilerDriver;
        use std::path::Path;

        let std_dir = kestrel_compiler::stdlib_path::repo_std_path();
        let std_dir = std_dir.as_path();
        let hello = std_dir.with_file_name("hello").join("main.ks");
        let user_path = hello.to_string_lossy().to_string();
        let user_path = user_path.as_str();
        if !Path::new(user_path).exists() {
            return; // this sample is not part of the repo on every checkout
        }

        // Walk the stdlib dir to mirror what the LSP does.
        let mut stdlib_paths: Vec<std::path::PathBuf> = Vec::new();
        crate::project::walk_kestrel_sources(std_dir, &mut stdlib_paths);
        let mut stdlib_map: HashMap<String, String> = HashMap::new();
        for p in &stdlib_paths {
            let canon = p.canonicalize().unwrap();
            stdlib_map.insert(
                canon.to_string_lossy().into_owned(),
                std::fs::read_to_string(&canon).unwrap(),
            );
        }

        let user_text = std::fs::read_to_string(user_path).unwrap();
        let mut user_map: HashMap<String, String> = HashMap::new();
        user_map.insert(user_path.to_string(), user_text.clone());

        // CLI-style baseline.
        let cli_diags = {
            let mut c = Compiler::new();
            c.load_std_dir(std_dir);
            let e = c.set_source(user_path, user_text.clone());
            c.build(e);
            let d = CompilerDriver::new(&c);
            let _ = d.infer_all();
            let _ = d.analyze_all(false);
            let mut msgs: Vec<String> = c.diagnostics().iter().map(|d| d.message.clone()).collect();
            msgs.sort();
            msgs
        };

        // Worker-style: route through WorkerState::sync.
        let worker_diags = {
            let mut state = WorkerState::fresh();
            sync(&mut state, &stdlib_map, &user_map);
            let d = CompilerDriver::new(&state.compiler);
            let _ = d.infer_all();
            let _ = d.analyze_all(false);
            let mut msgs: Vec<String> = state
                .compiler
                .diagnostics()
                .iter()
                .map(|d| d.message.clone())
                .collect();
            msgs.sort();
            msgs
        };

        assert_eq!(
            cli_diags, worker_diags,
            "worker first-build diagnostics differ from CLI;\n  cli={cli_diags:?}\n  worker={worker_diags:?}"
        );
    }

    /// Sorted diagnostic messages for a CLI-style fresh build of `files`.
    fn fresh_build_messages(files: &[(&str, &str)]) -> Vec<String> {
        use kestrel_compiler::Compiler;
        use kestrel_compiler_driver::CompilerDriver;

        let mut fresh = Compiler::new();
        for (path, text) in files {
            let e = fresh.set_source(path, (*text).into());
            fresh.build(e);
        }
        let driver = CompilerDriver::new(&fresh);
        let _ = driver.infer_all();
        let _ = driver.analyze_all(false);
        let mut msgs: Vec<String> = fresh
            .diagnostics()
            .iter()
            .map(|d| d.message.clone())
            .collect();
        msgs.sort();
        msgs
    }

    /// Regression for hECS "invalidation only lasts one revision": the
    /// worker despawns an edited file *after* queries ran and *before*
    /// `begin_revision`, and a request may then only re-parse that file.
    /// Memos for an untouched importer must still see the rename when a
    /// later, unrelated edit triggers the next full check.
    #[test]
    fn cross_file_rename_survives_an_unobserved_revision() {
        use kestrel_compiler_driver::CompilerDriver;

        let a_v1 = "module a\npublic func fa() {}\n";
        let a_v2 = "module a\npublic func fz() {}\n";
        let b = "module b\nimport a.(fa)\nfunc useIt() { fa() }\n";
        let c_v1 = "module c\nfunc other() {}\n";
        let c_v2 = "module c\nfunc other() {}\nfunc another() {}\n";
        let sources = |a: &str, c: &str| -> HashMap<String, String> {
            [("/tmp/a.ks", a), ("/tmp/b.ks", b), ("/tmp/c.ks", c)]
                .into_iter()
                .map(|(p, t)| (p.to_string(), t.to_string()))
                .collect()
        };
        let full_check = |state: &WorkerState| -> Vec<String> {
            let driver = CompilerDriver::new(&state.compiler);
            let _ = driver.infer_all();
            let _ = driver.analyze_all(false);
            let mut msgs: Vec<String> = state
                .compiler
                .diagnostics()
                .iter()
                .map(|d| d.message.clone())
                .collect();
            msgs.sort();
            msgs
        };

        let mut state = WorkerState::fresh();
        let no_std = Files::new();

        // Revision 1: everything resolves; populate the memos.
        sync(&mut state, &no_std, &sources(a_v1, c_v1));
        assert_eq!(full_check(&state), Vec::<String>::new());

        // Revision 2: rename in `a`, but only a parse-level request runs.
        sync(&mut state, &no_std, &sources(a_v2, c_v1));
        let a = state.compiler.files()["/tmp/a.ks"];
        let _ = state.compiler.parse(a);

        // Revision 3: an unrelated edit, then the full check.
        sync(&mut state, &no_std, &sources(a_v2, c_v2));
        let worker = full_check(&state);

        let fresh =
            fresh_build_messages(&[("/tmp/a.ks", a_v2), ("/tmp/b.ks", b), ("/tmp/c.ks", c_v2)]);
        assert!(
            fresh.iter().any(|m| m.contains("fa")),
            "fresh build should reject the stale import: {fresh:?}"
        );
        assert_eq!(
            worker, fresh,
            "persistent worker kept stale memos across revisions"
        );
    }

    /// Audit F20's failure scenario: deleting a file despawns its
    /// entities and builds nothing, so nothing re-marks the module. The
    /// importer must still see the declaration disappear.
    #[test]
    fn deleting_an_imported_file_invalidates_the_importer() {
        use kestrel_compiler_driver::CompilerDriver;

        let a = "module a\npublic func fa() {}\n";
        let b = "module b\nimport a.(fa)\nfunc useIt() { fa() }\n";
        let full_check = |state: &WorkerState| -> Vec<String> {
            let driver = CompilerDriver::new(&state.compiler);
            let _ = driver.infer_all();
            let _ = driver.analyze_all(false);
            let mut msgs: Vec<String> = state
                .compiler
                .diagnostics()
                .iter()
                .map(|d| d.message.clone())
                .collect();
            msgs.sort();
            msgs
        };

        let mut state = WorkerState::fresh();
        let no_std = Files::new();
        let both: HashMap<String, String> = [("/tmp/a.ks", a), ("/tmp/b.ks", b)]
            .into_iter()
            .map(|(p, t)| (p.to_string(), t.to_string()))
            .collect();
        sync(&mut state, &no_std, &both);
        assert_eq!(full_check(&state), Vec::<String>::new());

        let only_b: HashMap<String, String> = [("/tmp/b.ks".to_string(), b.to_string())].into();
        sync(&mut state, &no_std, &only_b);
        let worker = full_check(&state);

        let fresh = fresh_build_messages(&[("/tmp/b.ks", b)]);
        assert!(
            !fresh.is_empty(),
            "fresh build should reject the dangling import"
        );
        assert_eq!(
            worker, fresh,
            "deleted file's declarations still visible to the importer"
        );
    }

    /// Audit F23: deleting a function despawns its entity, so nothing
    /// ever demands its queries again. The errors they filed must not
    /// outlive it.
    #[test]
    fn deleting_a_function_drops_its_errors() {
        let v1 = "module a\nfunc ok() {}\nfunc bad() { nope() }\n";
        let v2 = "module a\nfunc ok() {}\n";
        let mut state = WorkerState::fresh();
        let no_std = Files::new();

        sync(
            &mut state,
            &no_std,
            &[("/tmp/a.ks".to_string(), v1.to_string())].into(),
        );
        let before = full_check_messages(&state);
        assert!(
            before.iter().any(|m| m.contains("nope")),
            "v1 should report the undefined name: {before:?}"
        );

        sync(
            &mut state,
            &no_std,
            &[("/tmp/a.ks".to_string(), v2.to_string())].into(),
        );
        let worker = full_check_messages(&state);
        assert_eq!(
            worker,
            fresh_build_messages(&[("/tmp/a.ks", v2)]),
            "a deleted function's errors are still reported"
        );
    }

    /// Audit F23, whole-file form: a deleted file's errors must go too.
    #[test]
    fn deleting_a_file_drops_its_errors() {
        let a = "module a\nfunc bad() { nope() }\n";
        let b = "module b\nfunc ok() {}\n";
        let mut state = WorkerState::fresh();
        let no_std = Files::new();

        let both: HashMap<String, String> = [("/tmp/a.ks", a), ("/tmp/b.ks", b)]
            .into_iter()
            .map(|(p, t)| (p.to_string(), t.to_string()))
            .collect();
        sync(&mut state, &no_std, &both);
        assert!(!full_check_messages(&state).is_empty());

        sync(
            &mut state,
            &no_std,
            &[("/tmp/b.ks".to_string(), b.to_string())].into(),
        );
        assert_eq!(
            full_check_messages(&state),
            fresh_build_messages(&[("/tmp/b.ks", b)]),
            "a deleted file's errors are still reported"
        );
    }

    /// Sorted diagnostic messages after the LSP's full check on `state`.
    fn full_check_messages(state: &WorkerState) -> Vec<String> {
        use kestrel_compiler_driver::CompilerDriver;

        let driver = CompilerDriver::new(&state.compiler);
        let _ = driver.infer_all();
        let _ = driver.analyze_all(false);
        let mut msgs: Vec<String> = state
            .compiler
            .diagnostics()
            .iter()
            .map(|d| d.message.clone())
            .collect();
        msgs.sort();
        msgs
    }

    /// End-to-end regression: rebuild user code in the persistent
    /// compiler and confirm diagnostics still match a CLI-style fresh
    /// build. This is the path the live LSP exercises on every edit
    /// — without the hierarchy-dep fix in hECS, queries that walked
    /// the module's children list returned stale dead-entity IDs from
    /// cache, producing bogus "X is not a type" / "no member" errors
    /// referencing entities with no `Name` component.
    #[test]
    fn rebuild_user_code_matches_fresh_diagnostics() {
        use kestrel_compiler::Compiler;
        use kestrel_compiler_driver::CompilerDriver;

        let std_dir = kestrel_compiler::stdlib_path::repo_std_path();
        let std_dir = std_dir.as_path();

        let user_path = "/tmp/repro_rebuild.ks".to_string();
        let v1 = "module hello\n\
                  public func add(x: Int64, y: Int64) -> Int64 { x + y }\n\
                  public struct Point { public var x: Int64; public var y: Int64 }\n\
                  public func origin() -> Point { Point(x: 0, y: 0) }\n";
        let v2 = "module hello\n\
                  public func add(x: Int64, y: Int64) -> Int64 { x + y }\n\
                  public struct Point { public var x: Int64; public var y: Int64 }\n\
                  public func origin() -> Point { Point(x: 0, y: 0) }\n\
                  public func sum_origin() -> Int64 { let p = origin(); add(p.x, p.y) }\n";

        let mut stdlib_paths: Vec<std::path::PathBuf> = Vec::new();
        crate::project::walk_kestrel_sources(std_dir, &mut stdlib_paths);
        let mut stdlib_map: HashMap<String, String> = HashMap::new();
        for p in &stdlib_paths {
            let canon = p.canonicalize().unwrap();
            stdlib_map.insert(
                canon.to_string_lossy().into_owned(),
                std::fs::read_to_string(&canon).unwrap(),
            );
        }

        // Worker first build (v1) → edit to v2 → second sync.
        let mut state = WorkerState::fresh();
        let mut user_v1: HashMap<String, String> = HashMap::new();
        user_v1.insert(user_path.clone(), v1.into());
        sync(&mut state, &stdlib_map, &user_v1);
        let mut user_v2: HashMap<String, String> = HashMap::new();
        user_v2.insert(user_path.clone(), v2.into());
        sync(&mut state, &stdlib_map, &user_v2);
        let driver = CompilerDriver::new(&state.compiler);
        let _ = driver.infer_all();
        let _ = driver.analyze_all(false);
        let mut worker_diags: Vec<String> = state
            .compiler
            .diagnostics()
            .iter()
            .map(|d| d.message.clone())
            .collect();
        worker_diags.sort();

        // Fresh CLI build of v2.
        let mut fresh = Compiler::new();
        fresh.load_std_dir(std_dir);
        let e = fresh.set_source(&user_path, v2.into());
        fresh.build(e);
        let driver = CompilerDriver::new(&fresh);
        let _ = driver.infer_all();
        let _ = driver.analyze_all(false);
        let mut fresh_diags: Vec<String> = fresh
            .diagnostics()
            .iter()
            .map(|d| d.message.clone())
            .collect();
        fresh_diags.sort();

        assert_eq!(
            worker_diags, fresh_diags,
            "rebuild after edit produced different diagnostics from fresh build;\n  worker={worker_diags:?}\n  fresh={fresh_diags:?}"
        );
    }

    #[tokio::test(flavor = "current_thread")]
    async fn verify_against_fresh_smoke() {
        // Smoke-test the validation path: with a small program that has
        // no diagnostics, persistent and fresh must produce the same
        // (empty) diagnostic set after several edit cycles. Doesn't
        // assert anything about the verify hook output (it logs to
        // stderr); it just confirms the comparison runs without panic.
        // Exercise the underlying function directly so the env var
        // doesn't need to be set in tests.
        let mut state = WorkerState::fresh();
        let stdlib: HashMap<String, String> = HashMap::new();
        let mut user_v1 = HashMap::new();
        user_v1.insert("/u/m.ks".to_string(), "module M".to_string());
        sync(&mut state, &stdlib, &user_v1);
        verify_against_fresh(&state);

        let mut user_v2 = HashMap::new();
        user_v2.insert("/u/m.ks".to_string(), "module M\nstruct A {}".to_string());
        sync(&mut state, &stdlib, &user_v2);
        verify_against_fresh(&state);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn stdlib_persists_across_user_changes() {
        // Stdlib entities must remain alive (and their query caches
        // warm) when only user code changes.
        let handle = CompilerHandle::spawn();
        let stdlib = arc_map(&[("/std/core.ks", "module Std\nstruct Std1 {}")]);
        let user_v1 = arc_map(&[("/u/m.ks", "module M")]);
        let user_v2 = arc_map(&[("/u/m.ks", "module M\nstruct U {}")]);

        let std_entity_v1: Entity = on_worker(&handle, &stdlib, &user_v1, |_, b| b["/std/core.ks"])
            .await
            .unwrap();
        let std_entity_v2: Entity = on_worker(&handle, &stdlib, &user_v2, |_, b| b["/std/core.ks"])
            .await
            .unwrap();
        assert_eq!(
            std_entity_v1, std_entity_v2,
            "stdlib must not be touched when user code changes"
        );
    }
}
