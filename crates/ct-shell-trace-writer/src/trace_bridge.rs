// Bridge between the wire protocol events and the TraceWriter API.
//
// TraceBridge holds a TraceWriter instance and translates each WireEvent
// into the appropriate sequence of TraceWriter method calls.
//
// The Nim CTFS backend packages all trace data (events, metadata, paths)
// into a single `.ct` container file, which the bridge places at
// `<out-dir>/trace.ct`: the bundle of the CodeTracer recorder CLI
// conventions ("Output Directory Structure") is `trace.ct`, `files/` and
// optional sidecars, whatever the recorded script is called. The bridge
// additionally writes a `symbols.json` sidecar in `finish()` so that
// launcher scripts and downstream tools can access the registered function
// names without parsing the binary container. Source paths are NOT exported
// as a JSON sidecar: they already live in the container's paths stream, and
// the bridge copies the source files themselves into `files/` (see
// `copy_source_files`) so the recorded bundle is self-contained.
//
// CTFS-only.  The shell trace writer is hard-pinned to CTFS: CodeTracer
// recorders offer no output-format choice.  The previous
// `TraceEventsFileFormat` dispatch (which selected between CTFS, the
// Rust-native CBOR+Zstd writer, and JSON) was removed in the 2026-05
// convention compliance pass.  Conversion to JSON for debugging or
// golden snapshots is the job of `ct print` from
// `codetracer-trace-format-nim`.

use std::collections::BTreeSet;
use std::error::Error;
use std::fs;
use std::path::{Path, PathBuf};

use codetracer_trace_types::{EventLogKind, FullValueRecord, Line, TypeKind, ValueRecord};
use codetracer_trace_writer_nim::trace_writer::TraceWriter;
use codetracer_trace_writer_nim::TraceEventsFileFormat;

use crate::wire_protocol::WireEvent;

/// The name of the trace container in the output directory. The recorder
/// CLI conventions name it `trace.ct`, so that `ct` finds every recording's
/// container under the same name.
pub const TRACE_CONTAINER: &str = "trace.ct";

/// The prefix of the staging directory the container is written in, inside
/// the output directory, until it is complete (see `TraceBridge::handle_start`).
const STAGING_PREFIX: &str = ".trace.ct.";

/// Create the CTFS trace writer.
///
/// The shell recorders always produce a `.ct` container with the canonical
/// multi-stream CTFS layout (steps.dat, calls.dat, paths.dat, etc.).  The
/// previous `Binary` and `Json` branches were removed in the 2026-05
/// convention compliance pass: CTFS is the only output format.
fn create_writer(program: &str, args: &[String]) -> Box<dyn TraceWriter> {
    codetracer_trace_writer_nim::create_trace_writer(program, args, TraceEventsFileFormat::Ctfs)
}

/// Connects wire protocol events to the TraceWriter API.
pub struct TraceBridge {
    writer: Box<dyn TraceWriter + Send>,
    output_dir: PathBuf,
    /// The private directory, inside `output_dir`, that the writer streams
    /// the container into, from `START` until `finish` moves the complete
    /// container to `<output_dir>/trace.ct`. Dropping it, as a failed run
    /// does, removes it with the partial container.
    staging: Option<tempfile::TempDir>,
    /// The working directory the recording names in `meta.dat`, applied at
    /// `START` (see `set_workdir`).
    workdir: Option<PathBuf>,
    /// Track the current file for auto-registering functions from CALL events.
    current_file: Option<String>,
    /// Track the current line for auto-registering functions from CALL events.
    current_line: i64,
    /// Whether `start()` has been called on the writer.
    started: bool,
    /// Program path from the START event.  Captured for diagnostic
    /// purposes; the recording itself now ships this through `meta.dat`
    /// inside the CTFS container.
    #[allow(dead_code)]
    program: String,
    /// All registered source file paths (in registration order).  The
    /// recording ships these through the CTFS paths stream inside the
    /// container; the bridge additionally copies the corresponding source
    /// files into `files/` in `finish()` (see `copy_source_files`) so the
    /// recorded bundle is self-contained.
    registered_paths: Vec<String>,
    /// All user function names (excluding `<toplevel>` and `<script>`), written as
    /// `symbols.json` sidecar for quick symbol search in the UI.
    registered_functions: BTreeSet<String>,
    /// Script-level positional parameters captured from CLI `--args`.
    ///
    /// Staged onto the `<script>` entry when `START` arrives. The canonical
    /// writer-owned `<toplevel>` remains argument-free, while the script
    /// frame displays `script $1 $2 ...` in the calltrace pane.
    script_args: Vec<String>,
    /// Args staged via `ARG` wire events that have not yet been consumed
    /// by a `CALL` event.  Drained on every `CALL` so each call frame's
    /// arg list is exactly the one the recorder emitted before it.
    pending_call_args: Vec<FullValueRecord>,
    /// User function frames opened by `CALL` and not yet closed by `RETURN`.
    ///
    /// The writer-owned `<toplevel>` and `<script>` frames are not counted.
    /// A script that calls `exit` inside a function ends with user frames
    /// still open, because no `RETURN` reaches them; `EXIT` closes those
    /// first so its exit code lands on `<script>` rather than on the
    /// innermost user frame. A `RETURN` with no user frame open is dropped
    /// so it cannot close `<script>` (see `handle_return`).
    open_user_frames: usize,
}

impl TraceBridge {
    /// Create a new TraceBridge.
    ///
    /// This does NOT call `start()` on the writer yet -- that happens when
    /// the START event is processed, since we need the program path from it.
    pub fn new(output_dir: &Path, program: &str, args: &[String]) -> Self {
        let writer = create_writer(program, args);
        TraceBridge {
            writer,
            output_dir: output_dir.to_path_buf(),
            staging: None,
            workdir: None,
            current_file: None,
            current_line: 1,
            started: false,
            program: program.to_string(),
            registered_paths: Vec::new(),
            registered_functions: BTreeSet::new(),
            script_args: args.to_vec(),
            pending_call_args: Vec::new(),
            open_user_frames: 0,
        }
    }

    /// Name `workdir` as the recording's working directory in `meta.dat`.
    ///
    /// Call it before the `START` event: the writer writes `meta.dat` at the
    /// first record and never rewrites it, so the working directory is
    /// handed to it when `START` is processed. Without it, `meta.dat` names
    /// no working directory.
    ///
    /// # Errors
    ///
    /// Refuses a path that is not UTF-8, and keeps none: every string
    /// `meta.dat` carries is UTF-8, and the path converted with replacement
    /// characters would name a directory that does not exist.
    pub fn set_workdir(&mut self, workdir: &Path) -> Result<(), String> {
        if workdir.to_str().is_none() {
            return Err(format!(
                "the working directory {} is not UTF-8, which meta.dat requires, \
                 so the trace names none",
                workdir.display()
            ));
        }
        self.workdir = Some(workdir.to_path_buf());
        Ok(())
    }

    /// Process a single wire protocol event.
    pub fn handle_event(&mut self, event: WireEvent) -> Result<(), Box<dyn Error>> {
        match event {
            WireEvent::Start {
                program,
                shell: _,
                shell_version: _,
            } => {
                if self.started {
                    // One stream records one run, which has one START. A
                    // second one is a recorder fault: it is reported and
                    // ignored, like a RETURN with no open call, rather than
                    // open a second root in the trace being written (see
                    // `handle_start`) or fail it.
                    eprintln!(
                        "ct-shell-trace-writer: warning: a second START (program={program}); ignored"
                    );
                    return Ok(());
                }
                self.handle_start(&program)?;
            }
            WireEvent::Path { file } => {
                let path = PathBuf::from(&file);
                TraceWriter::ensure_path_id(self.writer.as_mut(), &path);
                self.registered_paths.push(file);
            }
            WireEvent::Func { name, file, line } => {
                let path = PathBuf::from(&file);
                TraceWriter::ensure_function_id(self.writer.as_mut(), &name, &path, Line(line));
                if name != "<toplevel>" && name != "<script>" {
                    self.registered_functions.insert(name);
                }
            }
            WireEvent::Step { file, line } => {
                let path = PathBuf::from(&file);
                self.current_file = Some(file);
                self.current_line = line;
                TraceWriter::register_step(self.writer.as_mut(), &path, Line(line));
            }
            WireEvent::Call { name } => {
                self.handle_call(&name);
                self.open_user_frames += 1;
            }
            WireEvent::Arg {
                name,
                value,
                type_flag,
            } => {
                self.handle_arg(&name, &value, &type_flag);
            }
            WireEvent::Var {
                name,
                value,
                type_flag,
            } => {
                self.handle_var(&name, &value, &type_flag);
            }
            WireEvent::Write { content } => {
                TraceWriter::register_special_event(
                    self.writer.as_mut(),
                    EventLogKind::Write,
                    "",
                    &content,
                );
            }
            WireEvent::Error { cmd, status } => {
                let message = format!("command '{cmd}' exited with status {status}");
                TraceWriter::register_special_event(
                    self.writer.as_mut(),
                    EventLogKind::Error,
                    &cmd,
                    &message,
                );
            }
            WireEvent::Return { status } => {
                self.handle_return(status);
            }
            WireEvent::Exit { code } => {
                self.handle_exit(code);
            }
        }
        Ok(())
    }

    /// Create the trace container and call start().
    ///
    /// The container ends up at `<output_dir>/trace.ct`, but it is not
    /// written there. The Nim writer streams it to disk as the events arrive,
    /// and keeps only the directory of the path it is given: it names the
    /// file after the program instead, `<script>.ct`
    /// (`trace_writer_begin_events` in codetracer-trace-format-nim). So the
    /// container is written into a staging directory of its own, created
    /// inside the output directory so that `finish` can move the complete
    /// file to `trace.ct` with a single rename, and nothing else is ever
    /// written there. A file of the script's name already in the output
    /// directory is not touched, and `trace.ct` appears only once the whole
    /// bundle is written.
    ///
    /// # Errors
    ///
    /// Fails, naming `<output_dir>/trace.ct`, when the container cannot be
    /// created: a directory of that name is in the way, the staging
    /// directory cannot be created (an output directory that cannot be
    /// written), or the writer cannot create the container in it.
    fn handle_start(&mut self, program: &str) -> Result<(), Box<dyn Error>> {
        let container = self.output_dir.join(TRACE_CONTAINER);
        let cannot_create = |reason: String| -> Box<dyn Error> {
            format!(
                "cannot create the trace container {}: {reason}",
                container.display()
            )
            .into()
        };
        // A directory cannot be replaced by the finished file. Said now, it
        // stops the recording before any of it is written; `symlink_metadata`
        // because a symbolic link of that name is replaced, not followed.
        if fs::symlink_metadata(&container).is_ok_and(|m| m.is_dir()) {
            return Err(cannot_create(
                "a directory of that name is in the way".into(),
            ));
        }
        self.remove_leftover_staging_dirs();
        let staging = tempfile::Builder::new()
            .prefix(STAGING_PREFIX)
            .tempdir_in(&self.output_dir)
            .map_err(|e| {
                cannot_create(format!(
                    "cannot create a staging directory in {}: {e}",
                    self.output_dir.display()
                ))
            })?;
        TraceWriter::begin_writing_trace_events(
            self.writer.as_mut(),
            &staging.path().join(TRACE_CONTAINER),
        )
        .map_err(|e| cannot_create(e.to_string()))?;
        self.staging = Some(staging);

        // Before the first record, which writes `meta.dat`.
        if let Some(workdir) = &self.workdir {
            TraceWriter::set_workdir(self.writer.as_mut(), workdir);
        }

        let program_path = PathBuf::from(program);
        TraceWriter::start(self.writer.as_mut(), &program_path, Line(1));
        self.program = program.to_string();
        self.current_file = Some(program.to_string());
        self.current_line = 1;
        self.started = true;

        // The writer owns the canonical argument-free <toplevel> root.
        // Script argv belongs to a separate entry frame, just as a language's
        // main function follows that root. Opening <toplevel> again produces
        // two roots and violates trace-events.md's start() contract.
        // The matching script-frame close happens on the final EXIT event.
        //
        // Note: clone here is necessary because `handle_arg` borrows
        // `self` mutably and we cannot iterate `self.script_args` while
        // also calling `&mut self` methods.
        let script_args: Vec<String> = self.script_args.clone();
        for (idx, arg_value) in script_args.iter().enumerate() {
            // Use bash/zsh-style positional-parameter names ($1 .. $N).
            // The wire-protocol type flag is always "s" since shell
            // positional parameters are always strings at the OS level.
            let name = format!("${}", idx + 1);
            self.handle_arg(&name, arg_value, "s");
        }
        // Register the script entry call.  This drains the args we
        // just staged and pairs with the `register_return` emitted from
        // the EXIT handler.
        self.handle_call("<script>");
        Ok(())
    }

    /// Handle a CALL event: look up or auto-register the function, then register the call.
    ///
    /// Any `ARG` events that arrived since the previous `CALL` are drained
    /// from `pending_call_args` and passed to `register_call(fid, args)` so
    /// the call frame in the trace records its positional parameters
    /// (matching the canonical CTFS call-arg staging pattern from Ruby 1.21
    /// onwards).
    fn handle_call(&mut self, name: &str) {
        // Use current step's file/line as fallback for auto-registration.
        let file = self
            .current_file
            .clone()
            .unwrap_or_else(|| "<unknown>".to_string());
        let path = PathBuf::from(&file);
        let line = Line(self.current_line);

        let function_id = TraceWriter::ensure_function_id(self.writer.as_mut(), name, &path, line);
        if name != "<toplevel>" && name != "<script>" {
            self.registered_functions.insert(name.to_string());
        }
        // Drain any args staged by ARG events received since the previous CALL.
        // Even if the recorder never emits ARG (e.g. an old launcher), this is
        // a no-op: the pending list stays empty and we register an empty arg
        // vector, preserving pre-fix behaviour.
        let args = std::mem::take(&mut self.pending_call_args);
        TraceWriter::register_call(self.writer.as_mut(), function_id, args);
    }

    /// Close the innermost frame with the shell status `status` as an `Int`.
    fn register_int_return(&mut self, status: i64) {
        let type_id = TraceWriter::ensure_type_id(self.writer.as_mut(), TypeKind::Int, "Int");
        TraceWriter::register_return(
            self.writer.as_mut(),
            ValueRecord::Int { i: status, type_id },
        );
    }

    /// Handle a RETURN event: close the innermost user function frame.
    ///
    /// A `RETURN` with no user frame open has no `CALL` to match (the
    /// recorder lost it), and closing a frame for it would close the
    /// writer-owned `<script>` frame early, so that `EXIT` would then close
    /// `<toplevel>` with the exit code. It is reported and dropped.
    fn handle_return(&mut self, status: i64) {
        if self.open_user_frames == 0 {
            eprintln!(
                "ct-shell-trace-writer: warning: RETURN status={status} with no open function call; ignored"
            );
            return;
        }
        self.open_user_frames -= 1;
        self.register_int_return(status);
    }

    /// Handle the EXIT event: the shell ended with exit status `code`.
    ///
    /// `exit` inside a function ends the shell with that function's frame,
    /// and every frame below it, still open. Each one terminated with the
    /// exit status, so each is closed with it, innermost first, and then
    /// `<script>` is closed with the exit code: the script's exit code is
    /// the return value of its entry frame however the script ended.
    fn handle_exit(&mut self, code: i64) {
        while self.open_user_frames > 0 {
            self.open_user_frames -= 1;
            self.register_int_return(code);
        }
        self.register_int_return(code);
    }

    /// Handle an ARG event: stage one positional parameter for the next
    /// `CALL`.  Type-flag handling mirrors `handle_var` so the same wire-
    /// protocol type vocabulary applies (`i`/`s`/`a`/`A`/`F`).
    fn handle_arg(&mut self, name: &str, value: &str, type_flag: &str) {
        let value_record = self.value_record_for_flag(value, type_flag);
        let full = TraceWriter::arg(self.writer.as_mut(), name, value_record);
        self.pending_call_args.push(full);
    }

    /// Build a `ValueRecord` from a wire-protocol typed value.  Shared
    /// helper so `handle_var` and `handle_arg` agree on the type vocabulary.
    fn value_record_for_flag(&mut self, value: &str, type_flag: &str) -> ValueRecord {
        let (kind, lang_type) = match type_flag {
            "i" => (TypeKind::Int, "Int"),
            "s" => (TypeKind::String, "String"),
            "a" => (TypeKind::Seq, "Array"),
            "A" => (TypeKind::Struct, "AssocArray"),
            "F" => (TypeKind::Float, "Float"),
            _ => (TypeKind::String, "String"),
        };

        let type_id = TraceWriter::ensure_type_id(self.writer.as_mut(), kind, lang_type);

        match type_flag {
            "i" => {
                // Defensive parse: an unparseable integer falls back to 0
                // rather than dropping the arg or panicking.
                let i = value.parse::<i64>().unwrap_or(0);
                ValueRecord::Int { i, type_id }
            }
            "F" => {
                let f = value.parse::<f64>().unwrap_or(0.0);
                ValueRecord::Float { f, type_id }
            }
            // For "s", "a", "A", and default: store as String.  Arrays and
            // assoc arrays are surfaced as their bash/zsh `declare -p` text
            // representation; richer structural decoding is a follow-up.
            _ => ValueRecord::String {
                text: value.to_string(),
                type_id,
            },
        }
    }

    /// Handle a VAR event: map the type flag to TypeKind and create the ValueRecord.
    fn handle_var(&mut self, name: &str, value: &str, type_flag: &str) {
        let value_record = self.value_record_for_flag(value, type_flag);
        TraceWriter::register_variable_with_full_value(self.writer.as_mut(), name, value_record);
    }

    /// Finalize trace files. Call this after EXIT or on EOF.
    ///
    /// This finishes the events stream and closes the writer.  For the Nim
    /// CTFS backend, `close()` is the step that actually flushes the `.ct`
    /// container file to disk.  (`write_meta_dat` is called in between, but
    /// the streaming Nim writer writes `meta.dat` at the first record and
    /// ignores it, so the recorder id it is given does not reach the trace.)
    ///
    /// After the writer is closed, a `symbols.json` sidecar is written to the
    /// output directory so that launcher scripts and downstream tools can
    /// access the registered function names without parsing the binary `.ct`
    /// container.  The legacy `trace_metadata.json` / `trace_paths.json`
    /// sidecars were retired with the v3 CTFS rollout — that information now
    /// lives in `meta.dat` / the paths stream inside the container.
    ///
    /// The source files referenced by the trace are then copied into
    /// `files/` (see `copy_source_files`) so the recorded bundle is
    /// self-contained.  This is done only after `close()` has flushed the
    /// container, so a failure copying sources cannot corrupt the trace.
    ///
    /// Last, the complete container is moved from its staging directory to
    /// `<output_dir>/trace.ct`, replacing one a previous run left there (see
    /// `place_container`): a `trace.ct` written by this run means the whole
    /// bundle was written. The container is looked up in the staging
    /// directory before the sidecar and the source copies are written
    /// (`finished_container`), so a run whose staging directory another run
    /// removed fails before it writes anything into that run's bundle.
    ///
    /// # Errors
    ///
    /// Returns an error when no trace was written: the writer was never
    /// started because the event stream carried no `START` event. A run that
    /// ends that way has not "completed, trace written"
    /// (`Recorder-CLI-Conventions.md` §6 "Exit Codes"), so it must not report
    /// success; only the writer can tell, since a caller that tests for
    /// `trace.ct` cannot tell a fresh container from one a previous run
    /// left behind. (A `START` that fails to create the container is reported
    /// by `handle_event`, and the caller is expected to stop there.)
    /// Also returns an error, prefixed `failed to finalize trace:`, when
    /// finalizing the container or writing the bundle's sidecar and source
    /// copies fails.
    pub fn finish(&mut self) -> Result<(), Box<dyn Error>> {
        if !self.started {
            return Err("no trace was written: the event stream carried no START event".into());
        }
        fn finalize(e: impl std::fmt::Display) -> Box<dyn Error> {
            format!("failed to finalize trace: {e}").into()
        }
        TraceWriter::finish_writing_trace_events(self.writer.as_mut()).map_err(finalize)?;
        self.writer
            .write_meta_dat("codetracer-shell-recorders")
            .map_err(finalize)?;
        TraceWriter::close(self.writer.as_mut()).map_err(finalize)?;

        let container = self.finished_container().map_err(finalize)?;
        self.write_sidecar_files().map_err(finalize)?;
        self.copy_source_files().map_err(finalize)?;
        self.place_container(&container).map_err(finalize)?;
        Ok(())
    }

    /// Remove the staging directories earlier runs left in the output
    /// directory.
    ///
    /// A run removes its own staging directory whether it succeeds or fails,
    /// but only while the process lives to do it: a writer that is killed
    /// (`SIGKILL`, or a signal it does not catch, such as an interrupt from
    /// the terminal) leaves the directory, with a partial container in it,
    /// behind. Its random name is never used again, so the next run in the
    /// same output directory removes it, and the bundle it writes holds only
    /// its own entries.
    ///
    /// Only directories named with this writer's staging prefix are removed;
    /// a symbolic link of such a name is not followed or removed
    /// (`fs::remove_dir_all` removes a link itself, even one swapped in after
    /// the type was read). Each removal is reported, and a directory that
    /// cannot be removed is reported and left.
    ///
    /// Two runs in one output directory at the same time are not supported:
    /// they would replace each other's `trace.ct`. A writer cannot tell a
    /// staging directory a killed run left from one a live run is writing,
    /// so the later run's `START` removes the earlier run's, and the earlier
    /// run then fails when it finds its container gone, before it writes
    /// its sidecar or source copies into the later run's bundle
    /// (`finished_container`). Where an open file cannot be removed
    /// (Windows), the removal fails with a warning and both runs finish,
    /// the last one's `trace.ct` replacing the other's.
    fn remove_leftover_staging_dirs(&self) {
        let Ok(entries) = fs::read_dir(&self.output_dir) else {
            // The staging directory cannot be created either; that error
            // is the one reported.
            return;
        };
        for entry in entries.flatten() {
            let is_staging_name = entry
                .file_name()
                .to_str()
                .is_some_and(|name| name.starts_with(STAGING_PREFIX));
            // `DirEntry::file_type` does not follow a symbolic link.
            let is_dir = entry.file_type().is_ok_and(|t| t.is_dir());
            if !(is_staging_name && is_dir) {
                continue;
            }
            match fs::remove_dir_all(entry.path()) {
                Ok(()) => eprintln!(
                    "ct-shell-trace-writer: warning: removed the staging directory {} of a run \
                     that did not finish, or of another run still writing to this output \
                     directory",
                    entry.path().display()
                ),
                Err(e) => eprintln!(
                    "ct-shell-trace-writer: warning: cannot remove the staging directory {} of \
                     a run that did not finish, or of another run still writing to this output \
                     directory: {e}",
                    entry.path().display()
                ),
            }
        }
    }

    /// The container the writer finished: the one file it leaves in the
    /// staging directory, whatever it named it. Anything else there means
    /// the container is not the one expected.
    ///
    /// `finish` looks it up before it writes anything to the output
    /// directory. A staging directory that is gone was removed by the
    /// `START` of another run in the same output directory
    /// (`remove_leftover_staging_dirs`), and this run then fails without
    /// mixing its sidecar and source copies into that run's bundle.
    fn finished_container(&self) -> Result<PathBuf, Box<dyn Error>> {
        let staging = self
            .staging
            .as_ref()
            .ok_or("the trace container was never created")?;
        let entries = fs::read_dir(staging.path()).map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                format!(
                    "the staging directory {} is gone ({e}): another run in the same output \
                     directory removes it at its START, and two runs in one output directory \
                     at once are not supported",
                    staging.path().display()
                )
            } else {
                format!(
                    "cannot read the staging directory {}: {e}",
                    staging.path().display()
                )
            }
        })?;
        let written: Vec<PathBuf> = entries
            .map(|entry| entry.map(|e| e.path()))
            .collect::<Result<_, _>>()?;
        match written.as_slice() {
            [only] if fs::symlink_metadata(only).is_ok_and(|m| m.is_file()) => Ok(only.clone()),
            _ => Err(format!(
                "expected the writer to leave one container file in {}, found {written:?}",
                staging.path().display()
            )
            .into()),
        }
    }

    /// Move `container`, the file `finished_container` found in the staging
    /// directory, to `<output_dir>/trace.ct`, and remove the staging
    /// directory.
    ///
    /// The move is a rename within one directory tree, so a reader never
    /// sees a partial `trace.ct`, and it replaces a file of that name: on
    /// POSIX systems `rename` replaces the target atomically, and on Windows
    /// Rust's `fs::rename` replaces an existing file
    /// (<https://doc.rust-lang.org/std/fs/fn.rename.html>).
    fn place_container(&mut self, container: &Path) -> Result<(), Box<dyn Error>> {
        let staging = self
            .staging
            .take()
            .ok_or("the trace container was never created")?;
        let destination = self.output_dir.join(TRACE_CONTAINER);
        fs::rename(container, &destination).map_err(|e| {
            format!(
                "cannot move the finished container {} to {}: {e}",
                container.display(),
                destination.display()
            )
        })?;
        staging.close().map_err(|e| {
            format!(
                "wrote {} but cannot remove the staging directory: {e}",
                destination.display()
            )
        })?;
        Ok(())
    }

    /// Copy every recorded source file into the trace bundle's `files/`
    /// directory so the recording is self-contained.
    ///
    /// The source paths already live in the CTFS paths stream inside the
    /// `.ct` container (interned via `ensure_path_id` on each `Path` wire
    /// event and mirrored into `self.registered_paths`).  This method reads
    /// them straight from memory — there is deliberately no `paths.json` /
    /// `trace_paths.json` sidecar; the launcher no longer participates in
    /// source-file copying.
    ///
    /// `files/` reproduces each recorded source path below it, which is
    /// where the CodeTracer readers look a recorded path up: an absolute
    /// path `/a/b/c.sh` is copied to `files/a/b/c.sh` (the leading `/` is
    /// stripped and the remaining path is reproduced under `files/`).  A
    /// Windows path `C:/a/b/c.sh` loses its drive the same way and also
    /// lands at `files/a/b/c.sh`; see [`files_relative_path`] for the
    /// complete mapping.
    ///
    /// Paths that do not resolve to an existing regular file on disk are
    /// skipped: synthetic paths (`<toplevel>`, `<unknown>`), character
    /// devices under `/dev/*`, and files deleted between recording and
    /// finalization are all non-copyable and simply left out of `files/`.
    /// Duplicate paths (the same file registered more than once) copy the
    /// file at most once because the destination is idempotent.
    ///
    /// `files/` itself is created even when nothing can be copied (a script
    /// that deleted itself): the bundle of the recorder CLI conventions is
    /// `trace.ct` and `files/`, and a reader may rely on both.
    fn copy_source_files(&self) -> Result<(), Box<dyn Error>> {
        let files_dir = self.output_dir.join("files");
        std::fs::create_dir_all(&files_dir)?;

        for src in &self.registered_paths {
            let src_path = Path::new(src);

            // Only copy real, existing regular files.  `metadata()` follows
            // symlinks, so a symlink to a regular file is copied as its
            // target's contents (matching `cp` semantics).  Anything that is
            // not a regular file — directories, devices, sockets, or a path
            // that does not exist — is skipped.
            match std::fs::metadata(src_path) {
                Ok(meta) if meta.is_file() => {}
                _ => continue,
            }

            // A path with no place inside `files/` (one that climbs above
            // its root, or is not a plain file path at all) is left out,
            // like a path that names no file.
            let Some(relative) = files_relative_path(src) else {
                continue;
            };
            let dest = files_dir.join(relative);

            // `dest` keeps any `..` of the recorded path, so this creates
            // every directory the path passes through.  A POSIX reader that
            // joins the recorded path onto `files/` needs them: the kernel
            // resolves `files/a/b/../c.sh` only when `files/a/b` exists.
            if let Some(parent) = dest.parent() {
                std::fs::create_dir_all(parent)?;
            }
            std::fs::copy(src_path, &dest)?;
        }

        Ok(())
    }

    /// Write the `symbols.json` sidecar alongside the `trace.ct` container.
    ///
    /// This duplicates information already inside the binary container, but
    /// in a human-readable form that shell scripts and simple tools can
    /// consume without a CTFS reader.
    fn write_sidecar_files(&self) -> Result<(), Box<dyn Error>> {
        // symbols.json — array of function names for quick symbol lookup
        let symbols_json: String = format!(
            "[{}]",
            self.registered_functions
                .iter()
                .map(|n| serde_json_escape(n))
                .collect::<Vec<_>>()
                .join(",")
        );
        std::fs::write(self.output_dir.join("symbols.json"), symbols_json)?;

        Ok(())
    }
}

/// Map a recorded source path to the path of its copy relative to the trace
/// bundle's `files/` directory, or `None` when it has no place there.
///
/// The mapping is the one the trace readers apply when they look a recorded
/// path up in `files/`: the root, and on Windows the drive, is dropped and
/// the remaining components are kept.
///
/// - `/a/b/c.sh` -> `a/b/c.sh`
/// - `C:/a/b/c.sh` and `C:\a\b\c.sh` -> `a/b/c.sh`
/// - `//server/share/c.sh` (a UNC path) -> `server/share/c.sh`
/// - a relative path stays relative: `lib/c.sh` -> `lib/c.sh`
///
/// Empty and `.` components are dropped.  A `..` component is kept, so the
/// copy lands where the file system resolves it inside `files/`, the place
/// a reader that joins the recorded path onto `files/` opens:
/// `/a/b/../c.sh` -> `a/b/../c.sh`, which is `files/a/c.sh`.  A path whose
/// `..` would climb above the root of `files/` has no place there, since
/// copying it would write outside `files/`, and neither has a path that
/// ends in `..` or names nothing below the root (`/`, `/a/..`).
///
/// A backslash separates components only in a Windows path, one that starts
/// with a drive (`C:`) or a backslash: in a POSIX path it is an ordinary
/// file-name character.  A Windows path whose component holds a character
/// Windows forbids in file names (`C:relative`, `\\?\C:\x`) is not a plain
/// file path and is refused.
/// <https://learn.microsoft.com/en-us/windows/win32/fileio/naming-a-file>
///
/// This is pure string manipulation, independent of the host, so the
/// Windows mapping is the same, and tested, everywhere.
pub fn files_relative_path(src: &str) -> Option<PathBuf> {
    let bytes = src.as_bytes();
    let has_drive = bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':';
    let windows = has_drive || src.starts_with('\\');

    let rest = if has_drive {
        // `C:` must be followed by a separator: `C:x` is relative to the
        // drive's current directory, which a recording does not capture.
        let rest = &src[2..];
        if !rest.starts_with(['/', '\\']) {
            return None;
        }
        rest
    } else {
        src
    };

    let is_separator = |c: char| c == '/' || (windows && c == '\\');
    let mut components: Vec<&str> = Vec::new();
    // How many directories below the root of `files/` the components
    // reached so far; a `..` at depth 0 would leave `files/`.
    let mut depth = 0usize;
    for component in rest.split(is_separator) {
        match component {
            "" | "." => {}
            ".." => {
                depth = depth.checked_sub(1)?;
                components.push(component);
            }
            _ if windows && component.contains([':', '*', '?', '"', '<', '>', '|']) => {
                return None;
            }
            _ => {
                depth += 1;
                components.push(component);
            }
        }
    }

    match components.last() {
        None | Some(&"..") => None,
        Some(_) => Some(components.iter().collect()),
    }
}

/// Escape a string for embedding in JSON output.
///
/// Produces a quoted JSON string with backslash, double-quote, and control
/// character escaping per RFC 8259 section 7.
fn serde_json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if c.is_control() => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

#[cfg(test)]
mod tests {
    use super::files_relative_path;
    use std::path::PathBuf;

    fn mapped(src: &str) -> Option<PathBuf> {
        files_relative_path(src)
    }

    fn path(components: &[&str]) -> Option<PathBuf> {
        Some(components.iter().collect())
    }

    #[test]
    fn posix_absolute_path_drops_the_root() {
        assert_eq!(mapped("/a/b/c.sh"), path(&["a", "b", "c.sh"]));
        assert_eq!(mapped("//a//b/./c.sh"), path(&["a", "b", "c.sh"]));
    }

    #[test]
    fn posix_backslash_is_a_file_name_character() {
        assert_eq!(mapped("/a/b\\c.sh"), path(&["a", "b\\c.sh"]));
        assert_eq!(mapped("/a/x:y.sh"), path(&["a", "x:y.sh"]));
    }

    #[test]
    fn relative_path_stays_relative() {
        assert_eq!(mapped("lib/c.sh"), path(&["lib", "c.sh"]));
        assert_eq!(mapped("./c.sh"), path(&["c.sh"]));
    }

    #[test]
    fn windows_drive_path_drops_the_drive() {
        assert_eq!(mapped("C:/a/b/c.sh"), path(&["a", "b", "c.sh"]));
        assert_eq!(mapped("c:/a/c.sh"), path(&["a", "c.sh"]));
        assert_eq!(mapped("C:\\a\\b\\c.sh"), path(&["a", "b", "c.sh"]));
        assert_eq!(mapped("D:\\a/b\\c.sh"), path(&["a", "b", "c.sh"]));
    }

    #[test]
    fn windows_long_form_from_cygpath_maps_like_the_readers() {
        // `cygpath -m -l` of an MSYS `/tmp/...` path on a CI runner.
        assert_eq!(
            mapped("C:/Windows/ServiceProfiles/NetworkService/AppData/Local/Temp/x/f.sh"),
            path(&[
                "Windows",
                "ServiceProfiles",
                "NetworkService",
                "AppData",
                "Local",
                "Temp",
                "x",
                "f.sh"
            ])
        );
    }

    #[test]
    fn unc_path_keeps_server_and_share() {
        assert_eq!(
            mapped("//server/share/a/c.sh"),
            path(&["server", "share", "a", "c.sh"])
        );
        assert_eq!(
            mapped("\\\\server\\share\\a\\c.sh"),
            path(&["server", "share", "a", "c.sh"])
        );
    }

    #[test]
    fn dot_dot_resolves_inside_files_and_is_refused_above_it() {
        assert_eq!(mapped("/a/b/../c.sh"), path(&["a", "b", "..", "c.sh"]));
        assert_eq!(
            mapped("C:\\a\\b\\..\\c.sh"),
            path(&["a", "b", "..", "c.sh"])
        );
        assert_eq!(
            mapped("/a/b/../../c.sh"),
            path(&["a", "b", "..", "..", "c.sh"])
        );
        assert_eq!(mapped("/../c.sh"), None);
        assert_eq!(mapped("/a/../../c.sh"), None);
        assert_eq!(mapped("C:/../c.sh"), None);
        assert_eq!(mapped("../c.sh"), None);
    }

    #[test]
    fn path_with_nothing_to_copy_is_refused() {
        assert_eq!(mapped(""), None);
        assert_eq!(mapped("/"), None);
        assert_eq!(mapped("C:/"), None);
        assert_eq!(mapped("/a/.."), None);
        assert_eq!(mapped("/a/b/.."), None);
    }

    #[test]
    fn windows_path_that_is_not_a_plain_file_path_is_refused() {
        // Relative to the drive's current directory.
        assert_eq!(mapped("C:a/c.sh"), None);
        // Verbatim and device namespaces.
        assert_eq!(mapped("\\\\?\\C:\\a\\c.sh"), None);
        // An alternate data stream.
        assert_eq!(mapped("C:/a/c.sh:stream"), None);
    }

    #[test]
    fn synthetic_names_map_to_plain_relative_paths() {
        // `copy_source_files` skips these because no such file exists; the
        // mapping itself does not have to know them.
        assert_eq!(mapped("<unknown>"), path(&["<unknown>"]));
    }
}
